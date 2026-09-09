import Foundation
import CryptoKit

// MARK: - VaultTransferError

enum VaultTransferError: LocalizedError {
    case sourceVaultLocked
    case cannotOpenTarget
    case targetVaultNotSetup
    case wrongPassword
    case entryNotFound
    case transcodeFailure

    var errorDescription: String? {
        switch self {
        case .sourceVaultLocked:   return String(localized: "Source vault is locked")
        case .cannotOpenTarget:    return String(localized: "Cannot open the target vault file")
        case .targetVaultNotSetup: return String(localized: "Target vault has not been set up yet — unlock it at least once first")
        case .wrongPassword:       return String(localized: "Wrong password for the target vault")
        case .entryNotFound:       return String(localized: "Entry not found in source vault")
        case .transcodeFailure:    return String(localized: "Failed to re-encrypt entry data")
        }
    }
}

// MARK: - VaultTransferService

/// Copies or moves a single entry (and its password history) from the currently
/// active vault to a different vault, re-encrypting all fields on the fly.
enum VaultTransferService {

    /// Transfers `entryID` from the active vault to `targetVault`.
    ///
    /// - Parameters:
    ///   - entryID:          The UUID of the entry to transfer.
    ///   - targetVault:      Destination `VaultRecord`.
    ///   - targetPassword:   Master password of the target vault (needed to derive its DEK).
    ///   - deleteFromSource: When `true` the entry is deleted from the source vault after
    ///                       a successful copy (i.e. a "move" operation).
    static func transfer(
        entryID: UUID,
        to targetVault: VaultRecord,
        targetPassword: String,
        deleteFromSource: Bool
    ) async throws {
        // MARK: 1 — Source vault credentials
        guard let sourceDEK = MasterPasswordManager.shared.key else {
            throw VaultTransferError.sourceVaultLocked
        }
        guard let sourceVaultID = DatabaseManager.shared.vaultID else {
            throw VaultTransferError.sourceVaultLocked
        }

        // MARK: 2 — Open target vault (silent: no app-group sync, no notifications)
        let targetDB = DatabaseManager.secondary()
        targetDB.isSilent = true
        guard targetDB.openVault(at: targetVault.url) else {
            throw VaultTransferError.cannotOpenTarget
        }
        defer { targetDB.close() }

        // MARK: 3 — Derive target DEK
        guard let targetParams   = targetDB.getKDFParams(),
              let wrappedDEK     = targetDB.getWrappedDEK(),
              let targetVaultID  = targetDB.vaultID
        else { throw VaultTransferError.targetVaultNotSetup }

        print("[Transfer] targetVault KDF salt prefix: \(targetParams.salt.prefix(4).map { String(format: "%02x", $0) }.joined())")
        print("[Transfer] targetVault iterations: \(targetParams.iterations)")
        print("[Transfer] targetVault wrappedDEK prefix: \(wrappedDEK.prefix(8).map { String(format: "%02x", $0) }.joined())")

        let targetKEK: SymmetricKey
        do {
            targetKEK = try CryptoManager.deriveKey(
                from: targetPassword,
                salt: targetParams.salt,
                iterations: targetParams.iterations)
        } catch {
            throw VaultTransferError.wrongPassword
        }

        let targetDEK: SymmetricKey
        do {
            targetDEK = try CryptoManager.unwrapDEK(wrappedDEK, withKEK: targetKEK)
        } catch {
            throw VaultTransferError.wrongPassword
        }
        let targetDEKBytes = targetDEK.withUnsafeBytes { Data($0) }
        print("[Transfer] targetDEK prefix: \(targetDEKBytes.prefix(4).map { String(format: "%02x", $0) }.joined())")

        // MARK: 4 — Fetch source entry
        guard let entry = try DatabaseManager.shared.fetchAllEntries().first(where: { $0.id == entryID })
        else { throw VaultTransferError.entryNotFound }

        // MARK: 5 — Transcode all encrypted fields
        func transcodeField(_ blob: String, field: String) throws -> String {
            do {
                let plain = try CryptoManager.decrypt(
                    blob, key: sourceDEK,
                    aad: CryptoManager.aad(vaultID: sourceVaultID, entryID: entryID, fieldName: field))
                return try CryptoManager.encrypt(
                    plain, key: targetDEK,
                    aad: CryptoManager.aad(vaultID: targetVaultID, entryID: entryID, fieldName: field))
            } catch {
                throw VaultTransferError.transcodeFailure
            }
        }

        func transcodeOptional(_ blob: String?, field: String) throws -> String? {
            guard let blob else { return nil }
            return try transcodeField(blob, field: field)
        }

        let transcoded = Entry(
            id:                        entry.id,
            name:                      entry.name,
            username:                  entry.username,
            websites:                  entry.websites,
            encryptedPassword:         try transcodeOptional(entry.encryptedPassword,         field: "password"),
            encryptedPreviousPassword: try transcodeOptional(entry.encryptedPreviousPassword, field: "previous_password"),
            encryptedNote:             try transcodeOptional(entry.encryptedNote,             field: "note"),
            encryptedCardNumber:       try transcodeOptional(entry.encryptedCardNumber,       field: "card_number"),
            encryptedCardExpiry:       try transcodeOptional(entry.encryptedCardExpiry,       field: "card_expiry"),
            encryptedCardCVV:          try transcodeOptional(entry.encryptedCardCVV,          field: "card_cvv"),
            encryptedTOTPSecret:          try transcodeOptional(entry.encryptedTOTPSecret,            field: "totp_secret"),
            passkeyRelyingPartyId:        entry.passkeyRelyingPartyId,
            encryptedPasskeyCredentialId: try transcodeOptional(entry.encryptedPasskeyCredentialId, field: "passkey_credential_id"),
            encryptedPasskeyUserHandle:   try transcodeOptional(entry.encryptedPasskeyUserHandle,   field: "passkey_user_handle"),
            entryType:                    entry.entryType,
            isFavorite:                   entry.isFavorite,
            createdAt:                 entry.createdAt,
            updatedAt:                 entry.updatedAt
        )

        try targetDB.upsertEntry(transcoded)

        // MARK: 5.5 — Verify write: re-read entry from target and confirm encrypted fields survive
        let stored = try targetDB.fetchAllEntries().first(where: { $0.id == entryID })
        print("[Transfer] stored.encryptedPassword nil? \(stored?.encryptedPassword == nil)")
        print("[Transfer] transcoded.encryptedPassword nil? \(transcoded.encryptedPassword == nil)")
        print("[Transfer] sourceVaultID=\(sourceVaultID) targetVaultID=\(targetVaultID) entryID=\(entryID)")
        if let blob = stored?.encryptedPassword {
            let aad = CryptoManager.aad(vaultID: targetVaultID, entryID: entryID, fieldName: "password")
            if let plain = try? CryptoManager.decrypt(blob, key: targetDEK, aad: aad) {
                print("[Transfer] verify decrypt OK, pwd length=\(plain.count)")
            } else {
                print("[Transfer] verify decrypt FAILED")
                throw VaultTransferError.transcodeFailure
            }
        } else if transcoded.encryptedPassword != nil {
            print("[Transfer] WRITE FAILED: transcoded has password but stored doesn't")
            throw VaultTransferError.transcodeFailure
        }
        print("[Transfer] encryptedTOTPSecret nil after write? \(stored?.encryptedTOTPSecret == nil)")

        // MARK: 6 — Transfer password history
        let history = (try? DatabaseManager.shared.fetchPasswordHistory(for: entryID)) ?? []
        for row in history {
            guard let plain = try? CryptoManager.decrypt(
                row.encryptedPassword, key: sourceDEK,
                aad: CryptoManager.aad(vaultID: sourceVaultID, entryID: entryID, fieldName: "password")),
                  let reEncrypted = try? CryptoManager.encrypt(
                    plain, key: targetDEK,
                    aad: CryptoManager.aad(vaultID: targetVaultID, entryID: entryID, fieldName: "password"))
            else { continue }
            try? targetDB.insertPasswordHistory(PasswordHistoryEntry(
                id: row.id,
                entryId: entryID,
                encryptedPassword: reEncrypted,
                changedAt: row.changedAt
            ))
        }

        // MARK: 7 — Log to target vault activity log
        let targetEventID = UUID()
        let sourceVaultName = VaultRegistry.shared.activeVault?.name ?? "?"
        let targetEventDetail = "\(entry.name) ← \(sourceVaultName)"
        let targetEventAad = CryptoManager.aad(vaultID: targetVaultID, entryID: targetEventID,
                                               fieldName: "security_event")
        let targetEncDetail = try? CryptoManager.encrypt(targetEventDetail, key: targetDEK,
                                                         aad: targetEventAad)
        let targetDeviceName: String? = {
            // SyncStore is scoped by the VaultRegistry's VaultRecord.id (see SyncStore.shared),
            // not by the vault file's own internal vault_id (targetVaultID, used only for AAD
            // scoping above) — these are two independently-generated UUIDs. Using targetVaultID
            // here would silently write/read the wrong UserDefaults key.
            let n = UserDefaults.standard.string(forKey: SyncStore(vaultID: targetVault.id).deviceNameKey) ?? ""
            return n.isEmpty ? nil : n
        }()
        let targetEvent = SecurityEvent(id: targetEventID, type: .entryImportedFromVault,
                                        occurredAt: Date(), deviceName: targetDeviceName,
                                        detail: targetEncDetail == nil ? targetEventDetail : nil,
                                        encryptedDetail: targetEncDetail)
        try? targetDB.insertSecurityEvent(targetEvent)

        // MARK: 8 — Enqueue target vault sync upsert (picked up when user switches to that vault)
        // Scoped by targetVault.id (the VaultRegistry entry), not targetVaultID (the vault
        // file's own internal id) — see the targetDeviceName comment above for why these must
        // not be confused. Previously used targetVaultID here, which silently broke this whole
        // mechanism: the pending-transfer marker was written under a UserDefaults key that
        // SyncStore.shared (scoped by the registry id) never reads, so a copied entry never
        // synced to the group, before or after switching into the target vault.
        let targetStore = SyncStore(vaultID: targetVault.id)
        if targetStore.isConfigured {
            targetStore.addPendingTransferEntryID(entryID)
        }

        // MARK: 9 — Log to source vault activity log and sync
        let targetVaultName = VaultRegistry.shared.vaults.first(where: { $0.id == targetVaultID })?.name ?? "?"
        SecurityEventLogger.shared.log(.entryExportedToVault, detail: "\(entry.name) → \(targetVaultName)")
        if deleteFromSource {
            try DatabaseManager.shared.deleteEntry(id: entryID)
            SyncManager.shared.enqueueDelete(entryId: entryID)
        }
    }
}
