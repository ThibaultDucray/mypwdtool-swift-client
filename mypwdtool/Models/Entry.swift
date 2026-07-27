import Foundation

// MARK: - PasswordHistoryEntry

struct PasswordHistoryEntry {
    var id: UUID
    var entryId: UUID
    var encryptedPassword: String
    var changedAt: Date

    init(id: UUID = UUID(),
         entryId: UUID,
         encryptedPassword: String,
         changedAt: Date = Date()) {
        self.id = id
        self.entryId = entryId
        self.encryptedPassword = encryptedPassword
        self.changedAt = changedAt
    }
}

// MARK: - AppSettings

enum AppSettings {
    /// How often the app session locks and requires re-authentication (password or biometric).
    static let defaultExpiryHours: Int = 1
    /// Hard requirement: master password must be typed at least this often, independent of
    /// how often biometric unlock is used in between — biometric can never satisfy this.
    static let defaultPasswordExpiryDays: Int = 1
}

// MARK: - SortOption

enum SortOption: String, CaseIterable, Identifiable {
    case nameAsc    = "Name A→Z"
    case nameDesc   = "Name Z→A"
    case updatedAsc = "Updated ↑"
    case updatedDesc = "Updated ↓"

    var id: String { rawValue }
}

// MARK: - Entry Type

enum EntryType: String, Codable, CaseIterable {
    case login = "login"
    case card = "card"
}

// MARK: - Entry (unified model)

struct Entry: Identifiable, Equatable, Hashable {
    let id: UUID
    var name: String                        // unencrypted, required
    var username: String?                   // unencrypted
    var websites: [String]                  // unencrypted, one or more URLs
    var encryptedPassword: String?          // AES-GCM encrypted, base64
    var encryptedPreviousPassword: String?  // AES-GCM encrypted, stored during password-change flow
    var encryptedNote: String?              // AES-GCM encrypted, base64
    var encryptedCardNumber: String?        // AES-GCM encrypted, base64
    var encryptedCardExpiry: String?        // AES-GCM encrypted, base64
    var encryptedCardCVV: String?           // AES-GCM encrypted, base64
    var encryptedCardPin: String?           // AES-GCM encrypted, base64
    var encryptedTOTPSecret: String?        // AES-GCM encrypted base32 TOTP seed
    var passkeyRelyingPartyId: String?      // unencrypted RP ID, e.g. "github.com"
    var encryptedPasskeyCredentialId: String? // AES-GCM encrypted base64url credential ID
    var encryptedPasskeyUserHandle: String?   // AES-GCM encrypted base64url user handle
    var entryType: EntryType
    var isFavorite: Bool
    var createdAt: Date
    var updatedAt: Date
    /// Soft-delete marker — non-nil means "in the Bin". Set when the user deletes an entry
    /// (see EntryDetailViewModel), cleared on restore. Syncs like any other field via the
    /// existing upsert path, so all devices see the same Bin state; actual row removal only
    /// happens via the existing permanent-delete path, either by the user from within the Bin
    /// or automatically 30 days after this timestamp (see BinPurger).
    var deletedAt: Date?

    /// First non-empty URL — backward compat for AutoFill matching, search, sync.
    var website: String? {
        websites.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    init(
        id: UUID = UUID(),
        name: String,
        username: String? = nil,
        websites: [String] = [],
        encryptedPassword: String? = nil,
        encryptedPreviousPassword: String? = nil,
        encryptedNote: String? = nil,
        encryptedCardNumber: String? = nil,
        encryptedCardExpiry: String? = nil,
        encryptedCardCVV: String? = nil,
        encryptedCardPin: String? = nil,
        encryptedTOTPSecret: String? = nil,
        passkeyRelyingPartyId: String? = nil,
        encryptedPasskeyCredentialId: String? = nil,
        encryptedPasskeyUserHandle: String? = nil,
        entryType: EntryType = .login,
        isFavorite: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        deletedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.username = username
        self.websites = websites
        self.encryptedPassword = encryptedPassword
        self.encryptedPreviousPassword = encryptedPreviousPassword
        self.encryptedNote = encryptedNote
        self.encryptedCardNumber = encryptedCardNumber
        self.encryptedCardExpiry = encryptedCardExpiry
        self.encryptedCardCVV = encryptedCardCVV
        self.encryptedCardPin = encryptedCardPin
        self.encryptedTOTPSecret = encryptedTOTPSecret
        self.passkeyRelyingPartyId = passkeyRelyingPartyId
        self.encryptedPasskeyCredentialId = encryptedPasskeyCredentialId
        self.encryptedPasskeyUserHandle = encryptedPasskeyUserHandle
        self.entryType = entryType
        self.isFavorite = isFavorite
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }
}
