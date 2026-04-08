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
    case passwordRevealed       = "password_revealed"
    case syncGroupCreated       = "sync_group_created"
    case syncGroupJoined        = "sync_group_joined"
    case deviceRevoked          = "device_revoked"
    case selfRevoked            = "self_revoked"
    case csvImported            = "csv_imported"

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
        case .passwordRevealed:       return String(localized: "Password revealed")
        case .syncGroupCreated:       return String(localized: "Sync group created")
        case .syncGroupJoined:        return String(localized: "Sync group joined")
        case .deviceRevoked:          return String(localized: "Device revoked")
        case .selfRevoked:            return String(localized: "Device revoked (self-wipe)")
        case .csvImported:            return String(localized: "CSV import")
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
        case .passwordRevealed:       return "eye.fill"
        case .syncGroupCreated:       return "personalhotspot"
        case .syncGroupJoined:        return "iphone.and.arrow.forward"
        case .deviceRevoked:          return "xmark.shield.fill"
        case .selfRevoked:            return "exclamationmark.shield.fill"
        case .csvImported:            return "square.and.arrow.down.fill"
        }
    }

    var tintColor: Color {
        switch self {
        case .vaultUnlocked, .vaultUnlockedBiometric: return .green
        case .vaultLocked, .vaultLockedExpiry:        return .blue
        case .masterPasswordChanged:                  return .orange
        case .entryCreated, .entryUpdated:            return .accentColor
        case .entryDeleted:                           return .red
        case .passwordRevealed:                       return .purple
        case .syncGroupCreated, .syncGroupJoined:     return .teal
        case .deviceRevoked, .selfRevoked:            return .red
        case .csvImported:                            return .accentColor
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
}
