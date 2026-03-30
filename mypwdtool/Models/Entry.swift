import Foundation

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
    var website: String?                    // unencrypted
    var encryptedPassword: String?          // AES-GCM encrypted, base64
    var encryptedNote: String?              // AES-GCM encrypted, base64
    var encryptedCardNumber: String?        // AES-GCM encrypted, base64
    var encryptedCardExpiry: String?        // AES-GCM encrypted, base64
    var encryptedCardCVV: String?           // AES-GCM encrypted, base64
    var entryType: EntryType
    var createdAt: Date
    var updatedAt: Date
    /// 0 = v0 (direct MP-derived key, no AAD), 1 = v1 (DEK + AAD)
    var cryptoVersion: Int

    init(
        id: UUID = UUID(),
        name: String,
        username: String? = nil,
        website: String? = nil,
        encryptedPassword: String? = nil,
        encryptedNote: String? = nil,
        encryptedCardNumber: String? = nil,
        encryptedCardExpiry: String? = nil,
        encryptedCardCVV: String? = nil,
        entryType: EntryType = .login,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        cryptoVersion: Int = 1
    ) {
        self.id = id
        self.name = name
        self.username = username
        self.website = website
        self.encryptedPassword = encryptedPassword
        self.encryptedNote = encryptedNote
        self.encryptedCardNumber = encryptedCardNumber
        self.encryptedCardExpiry = encryptedCardExpiry
        self.encryptedCardCVV = encryptedCardCVV
        self.entryType = entryType
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.cryptoVersion = cryptoVersion
    }
}

// MARK: - PasswordHistoryEntry

struct PasswordHistoryEntry: Identifiable {
    let id: UUID
    let entryId: UUID
    let encryptedPassword: String   // AES-GCM encrypted, base64
    let changedAt: Date

    init(id: UUID = UUID(), entryId: UUID, encryptedPassword: String, changedAt: Date = Date()) {
        self.id = id
        self.entryId = entryId
        self.encryptedPassword = encryptedPassword
        self.changedAt = changedAt
    }
}

// MARK: - AppSettings

struct AppSettings {
    var passwordExpiryHours: Int = 4    // re-ask master password after N hours
    var pbkdf2Salt: Data                // stored in DB settings table, used for key derivation
    var verificationToken: String       // encrypted known plaintext to verify master password

    static let defaultExpiryHours = 4
}

// MARK: - SortOption

enum SortOption: String, CaseIterable, Identifiable {
    case nameAsc = "Nom ↑"
    case nameDesc = "Nom ↓"
    case updatedAsc = "Modifié ↑"
    case updatedDesc = "Modifié ↓"

    var id: String { rawValue }
}
