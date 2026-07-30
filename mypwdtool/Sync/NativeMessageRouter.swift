import Foundation
import CryptoKit

/// Implements the same native-messaging JSON action vocabulary as
/// `MyPwdTool Extension/SafariWebExtensionHandler.swift` (see its own doc comment for the full
/// action list), for the Chrome-macOS native host's XPC calls (see ChromeHostXPCListener.swift).
///
/// Deliberately not shared code with the Safari extension, even though the action set is
/// identical: this runs *inside* the already-running main app process, directly against the
/// vault it already has open — no cross-process vault access, no `VaultAccessCoordinator`
/// handshake, no `pending_sync_entries` indirection (an entry saved this way calls
/// `SyncManager.enqueueUpsert` directly, since `SyncManager` is right here in the same process).
/// The Safari extension's copy has to solve all of that because it runs in a genuinely separate,
/// sandboxed process; this one doesn't have that problem, so replicating its extra machinery
/// here would just be wrong, not merely redundant.
@MainActor
enum NativeMessageRouter {

    static func handle(_ message: [String: Any]) -> [String: Any] {
        guard let action = message["action"] as? String else {
            return ["error": "missing_action"]
        }
        switch action {
        case "getMatches":
            return handleGetMatches(domain: message["domain"] as? String ?? "")
        case "unlock":
            return handleUnlock(password: message["password"] as? String ?? "",
                                 domain: message["domain"] as? String ?? "")
        case "getCredential":
            return handleGetCredential(idString: message["id"] as? String ?? "")
        case "checkSaveCandidate":
            return handleCheckSaveCandidate(domain: message["domain"] as? String ?? "",
                                             username: message["username"] as? String ?? "",
                                             password: message["password"] as? String ?? "")
        case "savePassword":
            return handleSavePassword(domain: message["domain"] as? String ?? "",
                                       username: message["username"] as? String ?? "",
                                       password: message["password"] as? String ?? "",
                                       kind: message["kind"] as? String ?? "",
                                       entryIdString: message["entryId"] as? String)
        case "getLockState":
            return ["locked": !MasterPasswordManager.shared.isUnlocked]
        default:
            return ["error": "unknown_action"]
        }
    }

    // MARK: - getMatches / unlock / getCredential

    private static var vaultName: String? {
        VaultRegistry.shared.activeVault?.name
    }

    private static func handleGetMatches(domain: String) -> [String: Any] {
        guard MasterPasswordManager.shared.isUnlocked else {
            return ["locked": true, "vaultName": vaultName as Any]
        }
        return ["matches": matchingEntries(domain: domain), "vaultName": vaultName as Any]
    }

    private static func handleUnlock(password: String, domain: String) -> [String: Any] {
        guard !password.isEmpty else { return ["error": "wrong_password"] }
        do {
            let ok = try MasterPasswordManager.shared.unlock(password: password)
            guard ok else { return ["error": "wrong_password"] }
        } catch {
            return ["error": "wrong_password"]
        }
        return ["matches": matchingEntries(domain: domain), "vaultName": vaultName as Any]
    }

    private static func handleGetCredential(idString: String) -> [String: Any] {
        guard MasterPasswordManager.shared.isUnlocked, let key = MasterPasswordManager.shared.key else {
            return ["error": "locked"]
        }
        guard let entryID = UUID(uuidString: idString),
              let entries = try? DatabaseManager.shared.fetchActiveEntries(),
              let entry = entries.first(where: { $0.id == entryID })
        else {
            return ["error": "not_found"]
        }
        guard let encPwd = entry.encryptedPassword,
              let vaultID = DatabaseManager.shared.vaultID,
              let password = try? CryptoManager.decrypt(encPwd, key: key,
                  aad: CryptoManager.aad(vaultID: vaultID, entryID: entry.id, fieldName: "password"))
        else {
            return ["error": "not_found"]
        }
        SecurityEventLogger.shared.log(.passwordRevealed, detail: entry.name)
        // Same reasoning as the Safari extension: this gets typed into a real HTML field, so no
        // fallback-to-entry-name for an empty username here.
        return ["username": entry.username ?? "", "password": password]
    }

    // MARK: - checkSaveCandidate / savePassword

    private static func handleCheckSaveCandidate(domain: String, username: String, password: String) -> [String: Any] {
        guard MasterPasswordManager.shared.isUnlocked, let key = MasterPasswordManager.shared.key,
              let vaultID = DatabaseManager.shared.vaultID
        else {
            return ["kind": "locked"]
        }
        let candidates = entriesMatching(domain: domain)
        let usernameMatch = candidates.first { ($0.username ?? "").caseInsensitiveCompare(username) == .orderedSame }
        guard let existing = usernameMatch ?? (candidates.count == 1 ? candidates[0] : nil) else {
            return candidates.isEmpty ? ["kind": "create"] : ["kind": "none"]
        }
        if let encPwd = existing.encryptedPassword,
           let decrypted = try? CryptoManager.decrypt(encPwd, key: key,
               aad: CryptoManager.aad(vaultID: vaultID, entryID: existing.id, fieldName: "password")),
           decrypted == password {
            return ["kind": "none"]
        }
        return ["kind": "update", "entryId": existing.id.uuidString]
    }

    private static func handleSavePassword(
        domain: String, username: String, password: String, kind: String, entryIdString: String?
    ) -> [String: Any] {
        guard MasterPasswordManager.shared.isUnlocked, let key = MasterPasswordManager.shared.key,
              let vaultID = DatabaseManager.shared.vaultID
        else {
            return ["error": "locked"]
        }
        do {
            if kind == "update",
               let idString = entryIdString, let entryID = UUID(uuidString: idString),
               let entries = try? DatabaseManager.shared.fetchActiveEntries(),
               var entry = entries.first(where: { $0.id == entryID }) {
                // Archive the old password into Password History (matching EntryDetailViewModel's
                // normal save() flow) rather than encryptedPreviousPassword: that field is a
                // short-lived, interactive "start password change" undo helper (auto-expires
                // after 24h — see MasterPasswordManager/EntryDetailViewModel), not a permanent
                // record. Using it here made a remote password change show up in the UI as a
                // spurious "Previous" row indefinitely, instead of a normal Password History
                // entry like every other edit — reported live (2026-07-29). It was also a
                // correctness bug on its own: AAD is bound to the field name, so moving ciphertext
                // into a differently-named field without re-encrypting left it permanently
                // undecryptable, silently poisoning every future sync attempt for the entry. Not
                // touching encryptedPreviousPassword at all sidesteps that whole class of bug
                // rather than just re-encrypting correctly (an earlier, more complicated fix).
                if let oldEncrypted = entry.encryptedPassword {
                    let hist = PasswordHistoryEntry(entryId: entry.id, encryptedPassword: oldEncrypted)
                    try? DatabaseManager.shared.insertPasswordHistory(hist)
                }
                entry.encryptedPassword = try CryptoManager.encrypt(password, key: key,
                    aad: CryptoManager.aad(vaultID: vaultID, entryID: entry.id, fieldName: "password"))
                entry.updatedAt = Date()
                try DatabaseManager.shared.updateEntry(entry)
                SecurityEventLogger.shared.log(.entryUpdated, detail: entry.name)
                SyncManager.shared.enqueueUpsert(entry)
            } else {
                let entryID = UUID()
                let encryptedPassword = try CryptoManager.encrypt(password, key: key,
                    aad: CryptoManager.aad(vaultID: vaultID, entryID: entryID, fieldName: "password"))
                let entry = Entry(
                    id: entryID,
                    name: DuplicateDetector.extractDomain(domain) ?? domain,
                    username: username.isEmpty ? nil : username,
                    websites: [domain],
                    encryptedPassword: encryptedPassword
                )
                try DatabaseManager.shared.insertEntry(entry)
                SecurityEventLogger.shared.log(.entryCreated, detail: entry.name)
                SyncManager.shared.enqueueUpsert(entry)
            }
        } catch {
            return ["error": "write_failed"]
        }
        // This write happened in-process (unlike the Safari extension's, which runs in a
        // separate process and triggers this same notification naturally whenever
        // VaultAccessCoordinator closes and reopens the vault around it) — nothing else would
        // ever tell the UI this entry changed. Reusing `.databaseDidOpen` as a general "please
        // refresh" signal already has precedent: SyncManager posts it after applying an
        // externally-sourced entry change too (Sync/SyncManager.swift's `applyPayload`), which is
        // exactly the same shape of problem this is.
        NotificationCenter.default.post(name: .databaseDidOpen, object: nil)
        return ["success": true]
    }

    // MARK: - Helpers

    private static func entriesMatching(domain: String) -> [Entry] {
        guard !domain.isEmpty, let entries = try? DatabaseManager.shared.fetchActiveEntries() else { return [] }
        let targetDomain = DuplicateDetector.extractDomain(domain) ?? domain.lowercased()
        return entries.filter { entry in
            entry.websites.contains { DuplicateDetector.extractDomain($0) == targetDomain }
        }
    }

    private static func matchingEntries(domain: String) -> [[String: Any]] {
        entriesMatching(domain: domain).map { entry in
            ["id": entry.id.uuidString, "name": entry.name, "username": entry.username ?? ""]
        }
    }
}
