import Foundation
import CryptoKit

// MARK: - BackupError

enum BackupError: LocalizedError {
    case notUnlocked
    case invalidFile
    case unsupportedVersion
    case wrongPassword

    var errorDescription: String? {
        switch self {
        case .notUnlocked:        return String(localized: "Vault is locked")
        case .invalidFile:        return String(localized: "Invalid or unrecognised backup file")
        case .unsupportedVersion: return String(localized: "Unsupported backup format version")
        case .wrongPassword:      return String(localized: "Wrong password — cannot decrypt backup")
        }
    }
}

// MARK: - BackupPasswordHistoryEntry

struct BackupPasswordHistoryEntry: Codable {
    let password:   String
    let changed_at: String
}

// MARK: - BackupEntry
// Plaintext model used inside the backup payload.
// snake_case keys match the JSON output directly.

struct BackupEntry: Codable {
    let id:               String
    let name:             String
    let type:             String
    let username:         String?
    let website:          String?       // legacy — kept for backward compat when reading old backups
    let websites:         [String]?
    let password:         String?
    let previous_password: String?
    let note:             String?
    let card_number:      String?
    let card_expiry:      String?
    let card_cvv:         String?
    let totp_secret:      String?
    let password_history: [BackupPasswordHistoryEntry]?
    let created_at:       String
    let updated_at:       String
    // Both added 2026-09-05 (favorite/Bin state was silently dropped by every prior backup —
    // reported live). Optional, not defaulted-via-decoder — Swift's Codable has no built-in
    // "default when key missing" the way kotlinx.serialization does, so these decode to nil for
    // backups taken before this change, and callers treat nil as false/not-deleted explicitly.
    let is_favorite:      Bool?
    let deleted_at:       String?
}

// MARK: - BackupImportResult

struct BackupImportResult {
    let imported: Int
    let skipped:  Int
}

// MARK: - Internal payload wrapper

private struct EncryptedPayload: Codable {
    let entries: [BackupEntry]
}

// MARK: - Plain export envelope

private struct PlainEnvelope: Codable {
    let format:     String
    let version:    Int
    let created_at: String
    let vault_id:   String
    let entries:    [BackupEntry]
}

// MARK: - BackupManager

/// Handles encrypted (.mptbak) and plain (.json) backup/export/import.
///
/// Format — Encrypted (.mptbak):
/// ```json
/// {
///   "format":         "mypwdtool-backup",
///   "version":        1,
///   "created_at":     "ISO8601",
///   "entry_count":    42,
///   "kdf_algorithm":  "PBKDF2_SHA256",
///   "kdf_salt":       "<base64>",
///   "kdf_iterations": 400000,
///   "payload":        "<base64: 0x01 | nonce(12) | ciphertext | tag(16)>"
/// }
/// ```
/// The payload is AES-256-GCM with AAD = "mypwdtool-backup-v1", decrypted to
/// JSON: `{"entries":[…]}`.  Key = PBKDF2-SHA256(masterPassword, kdf_salt, kdf_iterations).
///
/// Format — Plain (.json):
/// Same structure without encryption; all entry fields are in cleartext.
enum BackupManager {

    static let encryptedExtension = "mptbak"
    static let plainExtension     = "json"

    // MARK: - Private constants

    private static let backupFormat   = "mypwdtool-backup"
    private static let exportFormat   = "mypwdtool-export"
    private static let currentVersion = 1
    private static let kdfIterations  = 400_000
    /// Additional authenticated data — binds the ciphertext to this exact use case.
    private static let aad = Data("mypwdtool-backup-v1".utf8)

    /// Used for encoding (this device's own exports never need fractional seconds) and as the
    /// first decode attempt.
    private static let iso8601: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private static let iso8601WithFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// Parses a timestamp from an imported backup. Same bug already found and fixed for sync
    /// payloads (see SyncManager.parseSyncDate's doc comment) — a Kotlin-produced backup's
    /// `Instant.toString()` timestamps almost always include fractional seconds
    /// ("…30.123456789Z"), which the plain `iso8601` formatter above can't parse, silently
    /// returning nil. For `deleted_at` specifically that meant an entry backed up from the Bin on
    /// Windows landed back in the normal (not-deleted) list on import instead — reproduced live
    /// (2026-09-05): of 4 Bin entries in a Windows backup, only 1 (the one whose deletedAt
    /// happened to carry zero sub-second precision) actually came back into the Bin on import.
    private static func parseBackupDate(_ string: String?) -> Date? {
        guard let string else { return nil }
        return iso8601WithFractional.date(from: string) ?? iso8601.date(from: string)
    }

    private static let prettyEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    // MARK: - Export encrypted (.mptbak)

    /// Encrypts all entries with a key derived from `password` and returns the
    /// JSON envelope as `Data`.  A fresh KDF salt is generated every call so
    /// successive exports produce distinct files even with the same password.
    static func exportEncrypted(password: String) throws -> Data {
        let (entries, _) = try gatherEntries()

        let salt      = CryptoManager.generateSalt()
        let backupKey = try CryptoManager.deriveKey(from: password, salt: salt,
                                                    iterations: kdfIterations)

        let payloadData = try prettyEncoder.encode(EncryptedPayload(entries: entries))
        let payloadJSON = String(data: payloadData, encoding: .utf8)!
        let encryptedPayload = try CryptoManager.encrypt(payloadJSON, key: backupKey, aad: aad)

        let envelope: [String: Any] = [
            "format":         backupFormat,
            "version":        currentVersion,
            "created_at":     iso8601.string(from: Date()),
            "entry_count":    entries.count,
            "kdf_algorithm":  "PBKDF2_SHA256",
            "kdf_salt":       salt.base64EncodedString(),
            "kdf_iterations": kdfIterations,
            "payload":        encryptedPayload
        ]
        return try JSONSerialization.data(withJSONObject: envelope,
                                         options: [.prettyPrinted, .sortedKeys])
    }

    // MARK: - Export plain (.json)

    /// Exports all entries as cleartext JSON.  Should only be called after the
    /// user has explicitly confirmed they understand the file is unencrypted.
    static func exportPlain() throws -> Data {
        let (entries, vaultID) = try gatherEntries()
        return try prettyEncoder.encode(PlainEnvelope(
            format:     exportFormat,
            version:    currentVersion,
            created_at: iso8601.string(from: Date()),
            vault_id:   vaultID.uuidString,
            entries:    entries
        ))
    }

    // MARK: - Import (auto-detect)

    /// Reads the "format" field and dispatches to the right importer.
    /// Pass `password` for encrypted files; ignored for plain files.
    @discardableResult
    static func importBackup(from data: Data, password: String? = nil) throws -> BackupImportResult {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let format = json["format"] as? String
        else { throw BackupError.invalidFile }

        switch format {
        case backupFormat:
            guard let pwd = password, !pwd.isEmpty else { throw BackupError.wrongPassword }
            return try importEncrypted(json: json, password: pwd)
        case exportFormat:
            return try importPlain(from: data)
        default:
            throw BackupError.invalidFile
        }
    }

    /// Returns `true` if `data` is an encrypted `.mptbak` file.
    static func isEncrypted(_ data: Data) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let format = json["format"] as? String else { return false }
        return format == backupFormat
    }

    // MARK: - Private: gather entries from vault

    private static func gatherEntries() throws -> ([BackupEntry], UUID) {
        let db = DatabaseManager.shared
        guard let key     = MasterPasswordManager.shared.key else { throw BackupError.notUnlocked }
        guard let vaultID = db.vaultID                        else { throw BackupError.notUnlocked }

        let entries = try db.fetchAllEntries()

        let result: [BackupEntry] = entries.map { entry in
            func dec(_ blob: String?, field: String) -> String? {
                guard let blob else { return nil }
                return try? CryptoManager.decrypt(
                    blob, key: key,
                    aad: CryptoManager.aad(vaultID: vaultID, entryID: entry.id, fieldName: field))
            }
            let historyRows = (try? db.fetchPasswordHistory(for: entry.id)) ?? []
            let passwordHistory: [BackupPasswordHistoryEntry]? = historyRows.isEmpty ? nil : historyRows.compactMap { row in
                guard let plain = try? CryptoManager.decrypt(
                    row.encryptedPassword, key: key,
                    aad: CryptoManager.aad(vaultID: vaultID, entryID: entry.id, fieldName: "password"))
                else { return nil }
                return BackupPasswordHistoryEntry(
                    password:   plain,
                    changed_at: iso8601.string(from: row.changedAt)
                )
            }

            return BackupEntry(
                id:                entry.id.uuidString,
                name:              entry.name,
                type:              entry.entryType.rawValue,
                username:          entry.username,
                website:           nil,
                websites:          entry.websites.isEmpty ? nil : entry.websites,
                password:          dec(entry.encryptedPassword,          field: "password"),
                previous_password: dec(entry.encryptedPreviousPassword,  field: "previous_password"),
                note:              dec(entry.encryptedNote,              field: "note"),
                card_number:       dec(entry.encryptedCardNumber,        field: "card_number"),
                card_expiry:       dec(entry.encryptedCardExpiry,        field: "card_expiry"),
                card_cvv:          dec(entry.encryptedCardCVV,           field: "card_cvv"),
                totp_secret:       dec(entry.encryptedTOTPSecret,        field: "totp_secret"),
                password_history:  passwordHistory,
                created_at:        iso8601.string(from: entry.createdAt),
                updated_at:        iso8601.string(from: entry.updatedAt),
                is_favorite:       entry.isFavorite,
                deleted_at:        entry.deletedAt.map { iso8601.string(from: $0) }
            )
        }
        return (result, vaultID)
    }

    // MARK: - Private: decrypt + import

    private static func importEncrypted(json: [String: Any], password: String) throws -> BackupImportResult {
        guard let version = json["version"] as? Int, version == currentVersion
        else { throw BackupError.unsupportedVersion }

        guard let saltB64  = json["kdf_salt"]       as? String,
              let saltData = Data(base64Encoded: saltB64),
              let iters    = json["kdf_iterations"]  as? Int,
              let payload  = json["payload"]          as? String
        else { throw BackupError.invalidFile }

        let backupKey: SymmetricKey
        do {
            backupKey = try CryptoManager.deriveKey(from: password, salt: saltData,
                                                    iterations: iters)
        } catch { throw BackupError.wrongPassword }

        let payloadJSON: String
        do {
            payloadJSON = try CryptoManager.decrypt(payload, key: backupKey, aad: aad)
        } catch { throw BackupError.wrongPassword }

        guard let payloadData = payloadJSON.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(EncryptedPayload.self, from: payloadData)
        else { throw BackupError.invalidFile }

        return try insertEntries(decoded.entries)
    }

    private static func importPlain(from data: Data) throws -> BackupImportResult {
        let envelope: PlainEnvelope
        do { envelope = try JSONDecoder().decode(PlainEnvelope.self, from: data) }
        catch { throw BackupError.invalidFile }

        guard envelope.format == exportFormat   else { throw BackupError.invalidFile }
        guard envelope.version == currentVersion else { throw BackupError.unsupportedVersion }
        return try insertEntries(envelope.entries)
    }

    // MARK: - Private: insert entries into vault

    private static func insertEntries(_ entries: [BackupEntry]) throws -> BackupImportResult {
        let db = DatabaseManager.shared
        guard let key     = MasterPasswordManager.shared.key else { throw BackupError.notUnlocked }
        guard let vaultID = db.vaultID                        else { throw BackupError.notUnlocked }

        let existingIDs = Set((try? db.fetchAllEntries())?.map { $0.id } ?? [])
        var imported = 0, skipped = 0

        for be in entries {
            guard let entryID = UUID(uuidString: be.id),
                  let type    = EntryType(rawValue: be.type),
                  !be.name.trimmingCharacters(in: .whitespaces).isEmpty
            else { skipped += 1; continue }

            if existingIDs.contains(entryID) { skipped += 1; continue }

            func enc(_ plain: String?, field: String) throws -> String? {
                guard let plain, !plain.isEmpty else { return nil }
                return try CryptoManager.encrypt(
                    plain, key: key,
                    aad: CryptoManager.aad(vaultID: vaultID, entryID: entryID, fieldName: field))
            }

            // Resolve websites: prefer new `websites` array, fall back to legacy `website`
            let resolvedWebsites = be.websites ?? be.website.map { [$0] } ?? []

            let entry = Entry(
                id:                        entryID,
                name:                      be.name,
                username:                  be.username,
                websites:                  resolvedWebsites,
                encryptedPassword:         try enc(be.password,          field: "password"),
                encryptedPreviousPassword: try enc(be.previous_password, field: "previous_password"),
                encryptedNote:             try enc(be.note,              field: "note"),
                encryptedCardNumber:       try enc(be.card_number,       field: "card_number"),
                encryptedCardExpiry:       try enc(be.card_expiry,       field: "card_expiry"),
                encryptedCardCVV:          try enc(be.card_cvv,          field: "card_cvv"),
                encryptedTOTPSecret:       try enc(be.totp_secret,       field: "totp_secret"),
                entryType:                 type,
                isFavorite:                be.is_favorite ?? false,
                createdAt:                 parseBackupDate(be.created_at) ?? Date(),
                updatedAt:                 parseBackupDate(be.updated_at) ?? Date(),
                deletedAt:                 parseBackupDate(be.deleted_at)
            )
            try db.insertEntry(entry)
            SyncManager.shared.enqueueUpsert(entry)

            // Restore password history
            if let history = be.password_history {
                for h in history {
                    guard let encPwd = try? enc(h.password, field: "password") else { continue }
                    let changedAt = parseBackupDate(h.changed_at) ?? Date()
                    let row = PasswordHistoryEntry(
                        entryId:           entryID,
                        encryptedPassword: encPwd,
                        changedAt:         changedAt
                    )
                    try? db.insertPasswordHistory(row)
                }
            }

            imported += 1
        }
        return BackupImportResult(imported: imported, skipped: skipped)
    }
}
