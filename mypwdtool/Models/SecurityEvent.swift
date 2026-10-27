import SwiftUI

// MARK: - SecurityEventType

enum SecurityEventType: String, CaseIterable {
    case vaultUnlocked          = "vault_unlock"
    case vaultUnlockedBiometric = "vault_unlock_biometric"
    case vaultLocked            = "vault_lock"
    case vaultLockedExpiry      = "vault_lock_expiry"
    case masterPasswordChanged  = "master_password_changed"
    case entryCreated           = "entry_created"
    case entryUpdated           = "entry_updated"
    case entryDeleted           = "entry_deleted"
    case entryTrashed           = "entry_trashed"
    case entryRestored          = "entry_restored"
    case passwordRevealed       = "password_revealed"
    case syncGroupCreated       = "sync_group_created"
    case syncGroupJoined        = "sync_group_joined"
    case deviceRevoked          = "device_revoked"
    case selfRevoked            = "self_revoked"
    case syncKeyRotated         = "sync_key_rotated"
    case csvImported            = "csv_imported"
    case passwordCopied         = "password_copied"
    case backupExported             = "backup_exported"
    case backupImported             = "backup_imported"
    case passwordHistoryRevealed    = "password_history_revealed"
    case breachedPasswordFound      = "breached_password_found"
    case entryExportedToVault       = "entry_exported_vault"
    case entryImportedFromVault     = "entry_imported_vault"
    case entryFavorited             = "entry_favorited"
    case cardNumberCopied           = "card_number_copied"
    case syncMessageUndecryptable   = "sync_message_undecryptable"
    case peerLeftSyncGroup          = "peer_left_sync_group"
    case syncInboxRecreated         = "sync_inbox_recreated"

    var displayName: String {
        switch self {
        case .vaultUnlocked:          return String(localized: "Vault unlocked")
        case .vaultUnlockedBiometric: return String(localized: "Vault unlocked (biometric)")
        case .vaultLocked:            return String(localized: "Vault locked")
        case .vaultLockedExpiry:      return String(localized: "Vault locked (timeout)")
        case .masterPasswordChanged:  return String(localized: "Master password changed")
        case .entryCreated:           return String(localized: "Entry created")
        case .entryUpdated:           return String(localized: "Entry updated")
        case .entryDeleted:           return String(localized: "Entry deleted")
        case .entryTrashed:           return String(localized: "Entry moved to Bin")
        case .entryRestored:          return String(localized: "Entry restored from Bin")
        case .passwordRevealed:       return String(localized: "Password revealed")
        case .syncGroupCreated:       return String(localized: "Sync group created")
        case .syncGroupJoined:        return String(localized: "Sync group joined")
        case .deviceRevoked:          return String(localized: "Device revoked")
        case .selfRevoked:            return String(localized: "Device revoked (self-wipe)")
        case .syncKeyRotated:         return String(localized: "Sync key rotated")
        case .syncMessageUndecryptable: return String(localized: "Sync message lost (undecryptable)")
        case .peerLeftSyncGroup:      return String(localized: "Device left sync group")
        case .syncInboxRecreated:     return String(localized: "Sync inbox recreated after relay error")
        case .csvImported:            return String(localized: "CSV import")
        case .passwordCopied:         return String(localized: "Password copied")
        case .backupExported:             return String(localized: "Backup exported")
        case .backupImported:             return String(localized: "Backup imported")
        case .passwordHistoryRevealed:    return String(localized: "Password history revealed")
        case .breachedPasswordFound:      return String(localized: "Breached password found")
        case .entryExportedToVault:       return String(localized: "Entry exported to vault")
        case .entryImportedFromVault:     return String(localized: "Entry imported from vault")
        case .entryFavorited:             return String(localized: "Entry favorited")
        case .cardNumberCopied:           return String(localized: "Card number copied")
        }
    }

    var systemImage: String {
        switch self {
        case .vaultUnlocked:          return "lock.open.fill"
        case .vaultUnlockedBiometric: return "faceid"
        case .vaultLocked:            return "lock.fill"
        case .vaultLockedExpiry:      return "timer"
        case .masterPasswordChanged:  return "key.fill"
        case .entryCreated:           return "plus.circle.fill"
        case .entryUpdated:           return "pencil.circle.fill"
        case .entryDeleted:           return "trash.fill"
        case .entryTrashed:           return "trash"
        case .entryRestored:          return "arrow.uturn.up.circle.fill"
        case .passwordRevealed:           return "eye.fill"
        case .passwordHistoryRevealed:    return "clock.arrow.circlepath"
        case .breachedPasswordFound:      return "shield.slash.fill"
        case .syncGroupCreated:       return "personalhotspot"
        case .syncGroupJoined:        return "iphone.and.arrow.forward"
        case .deviceRevoked:          return "xmark.shield.fill"
        case .selfRevoked:            return "exclamationmark.shield.fill"
        case .syncKeyRotated:         return "arrow.triangle.2.circlepath.circle.fill"
        case .syncMessageUndecryptable: return "exclamationmark.triangle.fill"
        case .peerLeftSyncGroup:      return "arrow.uturn.left.circle"
        case .syncInboxRecreated:     return "arrow.triangle.2.circlepath.circle"
        case .csvImported:            return "square.and.arrow.down.fill"
        case .passwordCopied:         return "doc.on.doc.fill"
        case .backupExported:         return "externaldrive.badge.checkmark"
        case .backupImported:         return "externaldrive.badge.plus"
        case .entryExportedToVault:   return "arrow.up.doc.fill"
        case .entryImportedFromVault: return "arrow.down.doc.fill"
        case .entryFavorited:         return "star.fill"
        case .cardNumberCopied:       return "doc.on.doc.fill"
        }
    }

    var tintColor: Color {
        switch self {
        case .vaultUnlocked, .vaultUnlockedBiometric: return .green
        case .vaultLocked, .vaultLockedExpiry:        return .blue
        case .masterPasswordChanged:                  return .orange
        case .entryCreated, .entryUpdated:            return .accentColor
        case .entryDeleted, .entryTrashed:            return .red
        case .entryRestored:                          return .green
        case .passwordRevealed, .passwordCopied,
             .passwordHistoryRevealed:                return .purple
        case .breachedPasswordFound:                  return .red
        case .syncGroupCreated, .syncGroupJoined:     return .teal
        case .deviceRevoked, .selfRevoked:            return .red
        case .syncKeyRotated:                          return .teal
        case .syncMessageUndecryptable:                return .orange
        case .peerLeftSyncGroup:                       return .secondary
        case .syncInboxRecreated:                      return .orange
        case .csvImported:                            return .accentColor
        case .backupExported, .backupImported:        return .indigo
        case .entryExportedToVault, .entryImportedFromVault: return .accentColor
        case .entryFavorited:         return .yellow
        case .cardNumberCopied:       return .purple
        }
    }
}

// MARK: - SecurityEvent

struct SecurityEvent: Identifiable {
    let id: UUID
    let type: SecurityEventType
    let occurredAt: Date
    let deviceName: String?
    let detail: String?          // Plaintext (non-sensitive or fallback when DEK unavailable)
    let encryptedDetail: String? // AES-GCM encrypted detail (base64)

    // MARK: UserDefaults serialization (for extension buffering)

    func toDict() -> [String: Any] {
        var d: [String: Any] = [
            "id": id.uuidString,
            "type": type.rawValue,
            "occurredAt": occurredAt.timeIntervalSince1970
        ]
        if let v = deviceName      { d["deviceName"]      = v }
        if let v = detail          { d["detail"]          = v }
        if let v = encryptedDetail { d["encryptedDetail"] = v }
        return d
    }

    static func fromDict(_ d: [String: Any]) -> SecurityEvent? {
        guard
            let idStr = d["id"] as? String, let id = UUID(uuidString: idStr),
            let typeRaw = d["type"] as? String, let type = SecurityEventType(rawValue: typeRaw),
            let ts = d["occurredAt"] as? TimeInterval
        else { return nil }
        return SecurityEvent(
            id: id,
            type: type,
            occurredAt: Date(timeIntervalSince1970: ts),
            deviceName: d["deviceName"] as? String,
            detail: d["detail"] as? String,
            encryptedDetail: d["encryptedDetail"] as? String
        )
    }
}
