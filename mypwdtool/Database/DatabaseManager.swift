import Foundation
import SQLite3
import CryptoKit
import Combine
// SQLITE_TRANSIENT is a C macro and doesn't bridge to Swift automatically
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

extension Notification.Name {
    static let databaseDidOpen = Notification.Name("databaseDidOpen")
    /// Posted after `password_audit` rows are written (background re-audit, manual health-check
    /// run) — lets `EntryListViewModel` refresh its cheap `breachedEntryIDs` cache without a full
    /// `loadEntries()`, now that `EntryRowView` no longer queries the audit table itself per row
    /// (see `EntryListViewModel.breachedEntryIDs`'s own doc comment for why that changed).
    static let passwordAuditDidUpdate = Notification.Name("passwordAuditDidUpdate")
}

// MARK: - DatabaseError

enum DatabaseError: LocalizedError {
    case cannotOpenDatabase(String)
    case queryFailed(String)
    case migrationFailed

    var errorDescription: String? {
        switch self {
        case .cannotOpenDatabase(let msg): return "Impossible d'ouvrir la base: \(msg)"
        case .queryFailed(let msg):        return "Erreur SQL: \(msg)"
        case .migrationFailed:             return "Échec de la migration de base"
        }
    }
}

// MARK: - DatabaseManager

/// Every method touches the single shared `sqlite3` connection with no internal locking of its
/// own — safety has always depended on every caller happening to already be on the main actor
/// (SwiftUI views/view models by default, SyncManager and NativeMessageRouter explicitly
/// @MainActor, FaviconService/PasswordHealthViewModel's background work hopping back via
/// `MainActor.run` before touching this). That was convention, not compiler-enforced — nothing
/// stopped a future `Task.detached`/`DispatchQueue.global` call from reintroducing a genuine
/// data race. Formalized as `@MainActor` (2026-07-29) after finding and fixing the analogous bug
/// in the Kotlin port (VaultDatabase, unsynchronized, hit by the new Chrome-extension socket
/// server's background threads) — this annotation makes the same class of bug a compile error
/// here instead of a live one.
@MainActor
final class DatabaseManager: ObservableObject {

    static let shared = DatabaseManager()
    private var db: OpaquePointer?

    @Published private(set) var isOpen: Bool = false
    private(set) var isReadOnly: Bool = true
    private(set) var currentVaultURL: URL?

    /// When true, `openCore` skips posting `.databaseDidOpen`.
    /// Set for secondary (vault-transfer) instances.
    var isSilent: Bool = false

    private init() {}

    /// Creates a secondary, non-shared instance for vault-transfer operations.
    /// Call `close()` when done.
    static func secondary() -> DatabaseManager { DatabaseManager() }

    // MARK: - Vault location

    /// The active vault's file, resolved however this process can. In the main app,
    /// `VaultRegistry`'s own `UserDefaults.standard` is populated directly. An extension/thin
    /// native-messaging-host process never shares that (different sandbox container), so it
    /// falls back to the filename `VaultRegistry.activateVault` mirrors into the App-Group-
    /// shared defaults — both resolve into the same `VaultStorage.directory`, since that's now
    /// the one place every vault file lives (see VaultStorage.swift).
    static var resolvedActiveVaultURL: URL? {
        if let activeURL = VaultRegistry.shared.activeVault?.url {
            return activeURL
        }
        guard let filename = AppGroup.defaults.string(forKey: "active_vault_filename") else {
            return nil
        }
        return VaultStorage.directory.appendingPathComponent(filename)
    }

    // MARK: - Open / Close

    /// Opens a specific vault file. Used when switching vaults.
    @discardableResult
    func openVault(at url: URL) -> Bool {
        do {
            try openCore(at: url, readOnly: false)
            return true
        } catch {
            print("[DB] openVault failed: \(error)")
            return false
        }
    }

    /// Opens (and creates if needed) the active vault, resolved via `resolvedActiveVaultURL`.
    @discardableResult
    func openSavedVault(readOnly: Bool = false) -> Bool {
        guard let url = DatabaseManager.resolvedActiveVaultURL else { return false }
        if readOnly && !FileManager.default.fileExists(atPath: url.path) { return false }
        do {
            try openCore(at: url, readOnly: readOnly)
            return true
        } catch {
            print("[DB] openSavedVault failed: \(error)")
            return false
        }
    }

    private func openCore(at url: URL, readOnly: Bool = false) throws {
        close()
        let flags: Int32 = readOnly
            ? SQLITE_OPEN_READONLY
            : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE

        guard sqlite3_open_v2(url.path, &db, flags, nil) == SQLITE_OK else {
            let msg = String(cString: sqlite3_errmsg(db))
            sqlite3_close(db); db = nil
            throw DatabaseError.cannotOpenDatabase(msg)
        }
        do {
            execute("PRAGMA journal_mode=DELETE;")
            execute("PRAGMA synchronous=FULL;")
            execute("PRAGMA foreign_keys=ON;")
            if !readOnly { try createTables() }
        } catch {
            sqlite3_close(db); db = nil
            throw error
        }
        currentVaultURL = url
        isOpen = true
        isReadOnly = readOnly
        if !isSilent { NotificationCenter.default.post(name: .databaseDidOpen, object: nil) }
    }

    func close() {
        guard db != nil else { return }
        sqlite3_close(db)
        db = nil
        currentVaultURL = nil
        isOpen = false
        isReadOnly = true
    }

    // MARK: - Vault access coordination (main app only — see VaultAccessCoordinator.swift)

    /// Registers this process as the long-lived holder for `VaultAccessCoordinator`: releases
    /// the connection when the extension (or a future Chrome host) asks to write, and reopens
    /// it afterward. Call once, from the main app only — an extension/thin-host process is the
    /// occasional *requester* in this handshake, never the holder, so it must never call this.
    /// Safe to call even if nothing outside this process ever actually requests access; it's
    /// just an idle observer until something does.
    @MainActor
    func startObservingVaultAccessRequests() {
        var wasOpenBeforeRelease = false
        VaultAccessCoordinator.observeAsHolder(
            onReleaseRequested: { [weak self] in
                guard let self else { return }
                wasOpenBeforeRelease = self.isOpen
                if self.isOpen { self.close() }
            },
            onReclaim: { [weak self] in
                guard let self, wasOpenBeforeRelease else { return }
                self.openSavedVault()
            }
        )
    }

    // MARK: - Schema

    private func createTables() throws {
        let sql = """
        CREATE TABLE IF NOT EXISTS settings (
            key   TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS vault (
            vault_id       TEXT PRIMARY KEY,
            schema_version INTEGER NOT NULL DEFAULT 1,
            created_at     TEXT NOT NULL,
            updated_at     TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS vault_kdf (
            vault_id       TEXT NOT NULL PRIMARY KEY,
            kdf_algorithm  TEXT NOT NULL DEFAULT 'PBKDF2_SHA256',
            kdf_salt       BLOB NOT NULL,
            kdf_iterations INTEGER NOT NULL DEFAULT 400000,
            FOREIGN KEY (vault_id) REFERENCES vault(vault_id)
        );

        CREATE TABLE IF NOT EXISTS vault_keys (
            vault_id    TEXT NOT NULL PRIMARY KEY,
            wrapped_dek BLOB NOT NULL,
            updated_at  TEXT NOT NULL,
            FOREIGN KEY (vault_id) REFERENCES vault(vault_id)
        );

        CREATE TABLE IF NOT EXISTS entries (
            id                            TEXT PRIMARY KEY,
            name                          TEXT NOT NULL,
            username                      TEXT,
            website                       TEXT,
            encrypted_password            TEXT,
            encrypted_note                TEXT,
            encrypted_card_number         TEXT,
            encrypted_card_expiry         TEXT,
            encrypted_card_cvv            TEXT,
            entry_type                    TEXT NOT NULL DEFAULT 'login',
            created_at                    TEXT NOT NULL,
            updated_at                    TEXT NOT NULL,
            websites                      TEXT,
            encrypted_previous_password   TEXT,
            encrypted_totp_secret         TEXT
        );

        CREATE TABLE IF NOT EXISTS password_history (
            id                 TEXT PRIMARY KEY,
            entry_id           TEXT NOT NULL,
            encrypted_password TEXT NOT NULL,
            changed_at         TEXT NOT NULL,
            FOREIGN KEY (entry_id) REFERENCES entries(id) ON DELETE CASCADE
        );

        CREATE TABLE IF NOT EXISTS security_events (
            id               TEXT PRIMARY KEY,
            event_type       TEXT NOT NULL,
            occurred_at      TEXT NOT NULL,
            device_name      TEXT,
            detail           TEXT,
            encrypted_detail TEXT
        );

        CREATE TABLE IF NOT EXISTS password_audit (
            entry_id             TEXT PRIMARY KEY,
            is_weak              INTEGER NOT NULL DEFAULT 0,
            is_reused            INTEGER NOT NULL DEFAULT 0,
            is_outdated          INTEGER NOT NULL DEFAULT 0,
            strength_raw         INTEGER,
            days_since_rotation  INTEGER,
            reuse_count          INTEGER NOT NULL DEFAULT 0,
            reused_entry_ids     TEXT,
            reused_entry_names   TEXT,
            audited_at           TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS duplicate_pairs (
            entry_id_a TEXT NOT NULL,
            entry_id_b TEXT NOT NULL,
            reason     TEXT NOT NULL,
            PRIMARY KEY (entry_id_a, entry_id_b)
        );

        CREATE TABLE IF NOT EXISTS favicons (
            domain     TEXT PRIMARY KEY,
            data       BLOB NOT NULL,
            fetched_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS pending_sync_entries (
            entry_id   TEXT PRIMARY KEY,
            updated_at TEXT NOT NULL
        );
        """

        if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }

        // Additive migrations — safe to run on every open; SQLite ignores duplicate columns.
        let migrations: [(table: String, column: String, ddl: String)] = [
            ("entries",        "websites",                     "ALTER TABLE entries ADD COLUMN websites TEXT;"),
            ("entries",        "encrypted_previous_password",  "ALTER TABLE entries ADD COLUMN encrypted_previous_password TEXT;"),
            ("entries",        "encrypted_totp_secret",        "ALTER TABLE entries ADD COLUMN encrypted_totp_secret TEXT;"),
            ("entries",        "is_favorite",                      "ALTER TABLE entries ADD COLUMN is_favorite INTEGER NOT NULL DEFAULT 0;"),
            ("entries",        "passkey_rp_id",                    "ALTER TABLE entries ADD COLUMN passkey_rp_id TEXT;"),
            ("entries",        "encrypted_passkey_credential_id",  "ALTER TABLE entries ADD COLUMN encrypted_passkey_credential_id TEXT;"),
            ("entries",        "encrypted_passkey_user_handle",    "ALTER TABLE entries ADD COLUMN encrypted_passkey_user_handle TEXT;"),
            ("password_audit", "hibp_breach_count",                "ALTER TABLE password_audit ADD COLUMN hibp_breach_count INTEGER;"),
            ("password_audit", "hibp_checked_at",                  "ALTER TABLE password_audit ADD COLUMN hibp_checked_at TEXT;"),
            ("entries",        "encrypted_card_pin",               "ALTER TABLE entries ADD COLUMN encrypted_card_pin TEXT;"),
            ("entries",        "deleted_at",                       "ALTER TABLE entries ADD COLUMN deleted_at TEXT;"),
        ]
        for m in migrations where !columnExists(m.column, in: m.table) {
            sqlite3_exec(db, m.ddl, nil, nil, nil)
        }
    }

    private func columnExists(_ column: String, in table: String) -> Bool {
        let sql = "PRAGMA table_info(\(table));"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let name = sqlite3_column_text(stmt, 1).map({ String(cString: $0) }), name == column {
                return true
            }
        }
        return false
    }

    // MARK: - Settings

    func getSetting(_ key: String) -> String? {
        let sql = "SELECT value FROM settings WHERE key = ?;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        sqlite3_bind_text(stmt, 1, key, -1, SQLITE_TRANSIENT)

        if sqlite3_step(stmt) == SQLITE_ROW {
            return String(cString: sqlite3_column_text(stmt, 0))
        }
        return nil
    }

    func setSetting(_ key: String, value: String) {
        let sql = "INSERT OR REPLACE INTO settings (key, value) VALUES (?, ?);"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_text(stmt, 1, key, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, value, -1, SQLITE_TRANSIENT)
        sqlite3_step(stmt)
    }

    // MARK: - Pending sync (entries written by a process that can't link SyncManager itself)

    /// `SyncManager.swift`/`SyncStore.swift` aren't linked into the Safari-extension target (see
    /// the shared-file lesson in project_security_bugs.md §5 in memory), so
    /// `SafariWebExtensionHandler`'s password-creation/update path can't call
    /// `SyncManager.shared.enqueueUpsert(_:)` directly the way every main-app write site does.
    /// This table is the cross-process substitute: mirrors the existing in-process
    /// `SyncStore.addPendingTransferEntryID`/`drainPendingTransferEntryIDs` pattern (used by
    /// `VaultTransferService`), but via the one channel that's actually reachable from another
    /// process — the shared vault file itself — since `UserDefaults.standard` isn't shared
    /// across the app/extension sandbox boundary the way that mechanism assumes.
    ///
    /// A plain upsert-by-id set, not a queue: writing the same entry again before it's drained
    /// just refreshes `updated_at` in place, so several rapid edits collapse into syncing the
    /// latest state once rather than piling up redundant entries — normal entry-level
    /// last-write-wins timestamps take it from there once it reaches `SyncManager`.
    func markPendingSync(entryID: UUID, updatedAt: Date) {
        let sql = "INSERT OR REPLACE INTO pending_sync_entries (entry_id, updated_at) VALUES (?, ?);"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_text(stmt, 1, entryID.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, iso8601(updatedAt), -1, SQLITE_TRANSIENT)
        sqlite3_step(stmt)
    }

    /// Returns and clears all pending entry IDs. Called from the main app only (see
    /// `SyncManager`'s `.databaseDidOpen` observer) — it's what actually has a `SyncManager` to
    /// hand these to.
    func drainPendingSyncEntryIDs() -> [UUID] {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT entry_id FROM pending_sync_entries;", -1, &stmt, nil) == SQLITE_OK else {
            return []
        }
        var ids: [UUID] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let ptr = sqlite3_column_text(stmt, 0), let id = UUID(uuidString: String(cString: ptr)) {
                ids.append(id)
            }
        }
        execute("DELETE FROM pending_sync_entries;")
        return ids
    }

    // MARK: - Entries CRUD

    func insertEntry(_ entry: Entry) throws {
        let sql = """
        INSERT INTO entries
            (id, name, username, website, encrypted_password, encrypted_note,
             encrypted_card_number, encrypted_card_expiry, encrypted_card_cvv,
             entry_type, created_at, updated_at, websites, encrypted_previous_password,
             encrypted_totp_secret, is_favorite,
             passkey_rp_id, encrypted_passkey_credential_id, encrypted_passkey_user_handle,
             encrypted_card_pin, deleted_at)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }

        bindEntry(stmt, entry: entry)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Inserts or replaces an entry. Safe to call when the entry may already exist.
    func upsertEntry(_ entry: Entry) throws {
        let sql = """
        INSERT OR REPLACE INTO entries
            (id, name, username, website, encrypted_password, encrypted_note,
             encrypted_card_number, encrypted_card_expiry, encrypted_card_cvv,
             entry_type, created_at, updated_at, websites, encrypted_previous_password,
             encrypted_totp_secret, is_favorite,
             passkey_rp_id, encrypted_passkey_credential_id, encrypted_passkey_user_handle,
             encrypted_card_pin, deleted_at)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
        bindEntry(stmt, entry: entry)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    func updateEntry(_ entry: Entry) throws {
        let sql = """
        UPDATE entries SET
            name = ?, username = ?, website = ?,
            encrypted_password = ?, encrypted_note = ?,
            encrypted_card_number = ?, encrypted_card_expiry = ?, encrypted_card_cvv = ?,
            entry_type = ?, created_at = ?, updated_at = ?,
            websites = ?, encrypted_previous_password = ?,
            encrypted_totp_secret = ?, is_favorite = ?,
            passkey_rp_id = ?, encrypted_passkey_credential_id = ?,
            encrypted_passkey_user_handle = ?,
            encrypted_card_pin = ?, deleted_at = ?
        WHERE id = ?;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }

        sqlite3_bind_text(stmt, 1,  entry.name, -1, SQLITE_TRANSIENT)
        bindOptional(stmt, index: 2, value: entry.username)
        bindOptional(stmt, index: 3, value: entry.website)            // first URL, legacy compat
        bindOptional(stmt, index: 4, value: entry.encryptedPassword)
        bindOptional(stmt, index: 5, value: entry.encryptedNote)
        bindOptional(stmt, index: 6, value: entry.encryptedCardNumber)
        bindOptional(stmt, index: 7, value: entry.encryptedCardExpiry)
        bindOptional(stmt, index: 8, value: entry.encryptedCardCVV)
        sqlite3_bind_text(stmt, 9,  entry.entryType.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 10, iso8601(entry.createdAt), -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 11, iso8601(entry.updatedAt), -1, SQLITE_TRANSIENT)
        bindOptional(stmt, index: 12, value: encodeWebsites(entry.websites))
        bindOptional(stmt, index: 13, value: entry.encryptedPreviousPassword)
        bindOptional(stmt, index: 14, value: entry.encryptedTOTPSecret)
        sqlite3_bind_int(stmt, 15, entry.isFavorite ? 1 : 0)
        bindOptional(stmt, index: 16, value: entry.passkeyRelyingPartyId)
        bindOptional(stmt, index: 17, value: entry.encryptedPasskeyCredentialId)
        bindOptional(stmt, index: 18, value: entry.encryptedPasskeyUserHandle)
        bindOptional(stmt, index: 19, value: entry.encryptedCardPin)
        bindOptional(stmt, index: 20, value: entry.deletedAt.map(iso8601))
        sqlite3_bind_text(stmt, 21, entry.id.uuidString, -1, SQLITE_TRANSIENT)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    func deleteEntry(id: UUID) throws {
        let sql = "DELETE FROM entries WHERE id = ?;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_text(stmt, 1, id.uuidString, -1, SQLITE_TRANSIENT)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    func deleteAllEntries() throws {
        let sql = "DELETE FROM entries;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    // MARK: - Duplicate pairs

    /// All stored pairs as (idA, idB, reasonString).
    func fetchDuplicatePairs() throws -> [(UUID, UUID, String)] {
        let sql = "SELECT entry_id_a, entry_id_b, reason FROM duplicate_pairs;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
        var result: [(UUID, UUID, String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard
                let a = sqlite3_column_text(stmt, 0).map({ UUID(uuidString: String(cString: $0)) }) ?? nil,
                let b = sqlite3_column_text(stmt, 1).map({ UUID(uuidString: String(cString: $0)) }) ?? nil
            else { continue }
            let reason = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            result.append((a, b, reason))
        }
        return result
    }

    /// Replaces all pairs involving `entryId` with the new set.
    func upsertDuplicatePairs(for entryId: UUID, pairs: [(UUID, UUID, String)]) throws {
        let delSQL = "DELETE FROM duplicate_pairs WHERE entry_id_a = ? OR entry_id_b = ?;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, delSQL, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_text(stmt, 1, entryId.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, entryId.uuidString, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }

        let insSQL = "INSERT OR REPLACE INTO duplicate_pairs (entry_id_a, entry_id_b, reason) VALUES (?, ?, ?);"
        for (a, b, reason) in pairs {
            var ins: OpaquePointer?
            defer { sqlite3_finalize(ins) }
            guard sqlite3_prepare_v2(db, insSQL, -1, &ins, nil) == SQLITE_OK else { continue }
            sqlite3_bind_text(ins, 1, a.uuidString, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(ins, 2, b.uuidString, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(ins, 3, reason, -1, SQLITE_TRANSIENT)
            sqlite3_step(ins)
        }
    }

    /// Removes all pairs that involve `entryId`.
    func removeDuplicatePairs(for entryId: UUID) throws {
        let sql = "DELETE FROM duplicate_pairs WHERE entry_id_a = ? OR entry_id_b = ?;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_text(stmt, 1, entryId.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, entryId.uuidString, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    // MARK: - Favicons

    func fetchFavicon(domain: String) -> Data? {
        let sql = "SELECT data FROM favicons WHERE domain = ?;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        sqlite3_bind_text(stmt, 1, domain, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        guard let ptr = sqlite3_column_blob(stmt, 0) else { return nil }
        let len = Int(sqlite3_column_bytes(stmt, 0))
        return Data(bytes: ptr, count: len)
    }

    func storeFavicon(domain: String, data: Data) throws {
        let sql = "INSERT OR REPLACE INTO favicons (domain, data, fetched_at) VALUES (?, ?, ?);"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_text(stmt, 1, domain, -1, SQLITE_TRANSIENT)
        _ = data.withUnsafeBytes { ptr in
            sqlite3_bind_blob(stmt, 2, ptr.baseAddress, Int32(data.count), SQLITE_TRANSIENT)
        }
        sqlite3_bind_text(stmt, 3, iso8601(Date()), -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    func setFavorite(_ favorite: Bool, forEntry id: UUID) throws {
        let sql = "UPDATE entries SET is_favorite = ?, updated_at = ? WHERE id = ?;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_int(stmt, 1, favorite ? 1 : 0)
        sqlite3_bind_text(stmt, 2, iso8601(Date()), -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, id.uuidString, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    func fetchEntry(id: UUID) -> Entry? {
        let sql = "SELECT * FROM entries WHERE id = ?;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        sqlite3_bind_text(stmt, 1, id.uuidString, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return rowToEntry(stmt)
    }

    func fetchAllEntries() throws -> [Entry] {
        let sql = "SELECT * FROM entries ORDER BY name ASC;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }

        var entries: [Entry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let entry = rowToEntry(stmt) {
                entries.append(entry)
            }
        }
        return entries
    }

    /// `fetchAllEntries()` minus anything in the Bin. This is the single funnel point every
    /// autofill/extension surface (Chrome native host, Safari extension, AutoFill credential
    /// provider, QuickType credential store) must go through for matching, credential reveal, and
    /// update detection — a binned entry is pending permanent deletion and must never be usable
    /// from any of those paths. Fixed live (2026-07-30) after each surface independently forgot
    /// this filter; centralized here so a future caller can't repeat that mistake.
    func fetchActiveEntries() throws -> [Entry] {
        try fetchAllEntries().filter { $0.deletedAt == nil }
    }

    // MARK: - Password History

    func insertPasswordHistory(_ history: PasswordHistoryEntry) throws {
        // OR IGNORE: sync re-sends the full history on every upsert (see SyncManager.applyPayload)
        // so the same id can legitimately arrive more than once — a plain INSERT would throw on
        // the primary-key collision instead of silently no-opping.
        let sql = """
        INSERT OR IGNORE INTO password_history (id, entry_id, encrypted_password, changed_at)
        VALUES (?,?,?,?);
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_text(stmt, 1, history.id.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, history.entryId.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, history.encryptedPassword, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, iso8601(history.changedAt), -1, SQLITE_TRANSIENT)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    func fetchPasswordHistory(for entryId: UUID) throws -> [PasswordHistoryEntry] {
        let sql = "SELECT * FROM password_history WHERE entry_id = ? ORDER BY changed_at DESC;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_text(stmt, 1, entryId.uuidString, -1, SQLITE_TRANSIENT)

        var results: [PasswordHistoryEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard
                let idStr  = col(stmt, 0).flatMap({ UUID(uuidString: $0) }),
                let eidStr = col(stmt, 1).flatMap({ UUID(uuidString: $0) }),
                let enc    = col(stmt, 2),
                let dateStr = col(stmt, 3),
                let date   = fromISO8601(dateStr)
            else { continue }
            results.append(PasswordHistoryEntry(id: idStr, entryId: eidStr, encryptedPassword: enc, changedAt: date))
        }
        return results
    }

    // MARK: - Security Events

    func insertSecurityEvent(_ event: SecurityEvent) throws {
        let sql = """
        INSERT INTO security_events
            (id, event_type, occurred_at, device_name, detail, encrypted_detail)
        VALUES (?,?,?,?,?,?);
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_text(stmt, 1, event.id.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, event.type.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, iso8601(event.occurredAt), -1, SQLITE_TRANSIENT)
        bindOptional(stmt, index: 4, value: event.deviceName)
        bindOptional(stmt, index: 5, value: event.detail)
        bindOptional(stmt, index: 6, value: event.encryptedDetail)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    func fetchSecurityEvents(limit: Int = 500) throws -> [SecurityEvent] {
        let sql = """
        SELECT id, event_type, occurred_at, device_name, detail, encrypted_detail
        FROM security_events
        ORDER BY occurred_at DESC
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_int(stmt, 1, Int32(limit))

        var results: [SecurityEvent] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard
                let idStr      = col(stmt, 0).flatMap({ UUID(uuidString: $0) }),
                let typeStr    = col(stmt, 1),
                let type       = SecurityEventType(rawValue: typeStr),
                let dateStr    = col(stmt, 2),
                let date       = fromISO8601(dateStr)
            else { continue }
            results.append(SecurityEvent(
                id: idStr,
                type: type,
                occurredAt: date,
                deviceName: col(stmt, 3),
                detail: col(stmt, 4),
                encryptedDetail: col(stmt, 5)
            ))
        }
        return results
    }

    /// Deletes events older than `maxAgeDays` days and keeps at most `maxCount` total.
    func pruneSecurityEvents(maxCount: Int, maxAgeDays: Int) throws {
        let cutoff = iso8601(Date().addingTimeInterval(-Double(maxAgeDays) * 86_400))
        let ageSQL = "DELETE FROM security_events WHERE occurred_at < ?;"
        var s1: OpaquePointer?
        defer { sqlite3_finalize(s1) }
        if sqlite3_prepare_v2(db, ageSQL, -1, &s1, nil) == SQLITE_OK {
            sqlite3_bind_text(s1, 1, cutoff, -1, SQLITE_TRANSIENT)
            sqlite3_step(s1)
        }

        // Keep only the most recent maxCount rows
        let countSQL = """
        DELETE FROM security_events
        WHERE id NOT IN (
            SELECT id FROM security_events ORDER BY occurred_at DESC LIMIT ?
        );
        """
        var s2: OpaquePointer?
        defer { sqlite3_finalize(s2) }
        if sqlite3_prepare_v2(db, countSQL, -1, &s2, nil) == SQLITE_OK {
            sqlite3_bind_int(s2, 1, Int32(maxCount))
            sqlite3_step(s2)
        }
    }

    // MARK: - Vault metadata (v1)

    /// Returns the vault_id stored in the `vault` table, or nil if not yet initialised.
    var vaultID: UUID? {
        let sql = "SELECT vault_id FROM vault LIMIT 1;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW,
              let ptr = sqlite3_column_text(stmt, 0)
        else { return nil }
        return UUID(uuidString: String(cString: ptr))
    }

    /// Returns true if the v1 schema (vault table with a row) is present.
    var isV1Schema: Bool { vaultID != nil }

    /// Returns true if a wrapped DEK is stored for this vault.
    var hasWrappedDEK: Bool {
        let sql = "SELECT COUNT(*) FROM vault_keys;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW
        else { return false }
        return sqlite3_column_int(stmt, 0) > 0
    }

    struct KDFParams {
        let salt: Data
        let iterations: Int
        let algorithm: String
    }

    func getKDFParams() -> KDFParams? {
        let sql = "SELECT kdf_salt, kdf_iterations, kdf_algorithm FROM vault_kdf LIMIT 1;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW
        else { return nil }
        guard let saltPtr = sqlite3_column_blob(stmt, 0) else { return nil }
        let saltLen = Int(sqlite3_column_bytes(stmt, 0))
        let salt = Data(bytes: saltPtr, count: saltLen)
        let iterations = Int(sqlite3_column_int(stmt, 1))
        let algorithm = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? "PBKDF2_SHA256"
        return KDFParams(salt: salt, iterations: iterations, algorithm: algorithm)
    }

    func getWrappedDEK() -> Data? {
        let sql = "SELECT wrapped_dek FROM vault_keys LIMIT 1;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW,
              let ptr = sqlite3_column_blob(stmt, 0)
        else { return nil }
        let len = Int(sqlite3_column_bytes(stmt, 0))
        return Data(bytes: ptr, count: len)
    }

    /// Creates the vault row and stores KDF params + wrapped DEK (first v1 setup or after v0→v1 migration).
    func saveV1Keys(vaultID: UUID, kdfSalt: Data, kdfIterations: Int, wrappedDEK: Data) {
        let now = iso8601(Date())
        let vid = vaultID.uuidString

        sqlite3_exec(db, "BEGIN;", nil, nil, nil)

        // Insert or replace vault row
        var s1: OpaquePointer?
        defer { sqlite3_finalize(s1) }
        sqlite3_prepare_v2(db,
            "INSERT OR REPLACE INTO vault (vault_id, schema_version, created_at, updated_at) VALUES (?,1,?,?);",
            -1, &s1, nil)
        sqlite3_bind_text(s1, 1, vid,  -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(s1, 2, now,  -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(s1, 3, now,  -1, SQLITE_TRANSIENT)
        sqlite3_step(s1)

        // Insert or replace KDF params
        var s2: OpaquePointer?
        defer { sqlite3_finalize(s2) }
        sqlite3_prepare_v2(db,
            "INSERT OR REPLACE INTO vault_kdf (vault_id, kdf_algorithm, kdf_salt, kdf_iterations) VALUES (?,'PBKDF2_SHA256',?,?);",
            -1, &s2, nil)
        sqlite3_bind_text(s2, 1, vid, -1, SQLITE_TRANSIENT)
        kdfSalt.withUnsafeBytes { _ = sqlite3_bind_blob(s2, 2, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT) }
        sqlite3_bind_int(s2, 3, Int32(kdfIterations))
        sqlite3_step(s2)

        // Insert or replace wrapped DEK
        var s3: OpaquePointer?
        defer { sqlite3_finalize(s3) }
        sqlite3_prepare_v2(db,
            "INSERT OR REPLACE INTO vault_keys (vault_id, wrapped_dek, updated_at) VALUES (?,?,?);",
            -1, &s3, nil)
        sqlite3_bind_text(s3, 1, vid, -1, SQLITE_TRANSIENT)
        wrappedDEK.withUnsafeBytes { _ = sqlite3_bind_blob(s3, 2, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT) }
        sqlite3_bind_text(s3, 3, now, -1, SQLITE_TRANSIENT)
        sqlite3_step(s3)

        sqlite3_exec(db, "COMMIT;", nil, nil, nil)
    }

    /// Updates only the wrapped DEK and KDF params (password change — no entry re-encryption).
    func rewrapDEK(vaultID: UUID, newKDFSalt: Data, newIterations: Int, newWrappedDEK: Data) {
        let now = iso8601(Date())
        let vid = vaultID.uuidString
        sqlite3_exec(db, "BEGIN;", nil, nil, nil)

        var s1: OpaquePointer?
        defer { sqlite3_finalize(s1) }
        sqlite3_prepare_v2(db,
            "INSERT OR REPLACE INTO vault_kdf (vault_id, kdf_algorithm, kdf_salt, kdf_iterations) VALUES (?,'PBKDF2_SHA256',?,?);",
            -1, &s1, nil)
        sqlite3_bind_text(s1, 1, vid, -1, SQLITE_TRANSIENT)
        newKDFSalt.withUnsafeBytes { _ = sqlite3_bind_blob(s1, 2, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT) }
        sqlite3_bind_int(s1, 3, Int32(newIterations))
        sqlite3_step(s1)

        var s2: OpaquePointer?
        defer { sqlite3_finalize(s2) }
        sqlite3_prepare_v2(db,
            "INSERT OR REPLACE INTO vault_keys (vault_id, wrapped_dek, updated_at) VALUES (?,?,?);",
            -1, &s2, nil)
        sqlite3_bind_text(s2, 1, vid, -1, SQLITE_TRANSIENT)
        newWrappedDEK.withUnsafeBytes { _ = sqlite3_bind_blob(s2, 2, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT) }
        sqlite3_bind_text(s2, 3, now, -1, SQLITE_TRANSIENT)
        sqlite3_step(s2)

        sqlite3_exec(db, "COMMIT;", nil, nil, nil)
    }

    // MARK: - Password Audit

    /// Bulk-upserts audit records in a single transaction.
    func upsertAuditRecords(_ records: [AuditRecord]) throws {
        guard !records.isEmpty else { return }
        // ON CONFLICT DO UPDATE preserves hibp_breach_count / hibp_checked_at
        // that were stored by a separate HIBP check — INSERT OR REPLACE would wipe them.
        let sql = """
        INSERT INTO password_audit
            (entry_id, is_weak, is_reused, is_outdated, strength_raw, days_since_rotation,
             reuse_count, reused_entry_ids, reused_entry_names, audited_at)
        VALUES (?,?,?,?,?,?,?,?,?,?)
        ON CONFLICT(entry_id) DO UPDATE SET
            is_weak             = excluded.is_weak,
            is_reused           = excluded.is_reused,
            is_outdated         = excluded.is_outdated,
            strength_raw        = excluded.strength_raw,
            days_since_rotation = excluded.days_since_rotation,
            reuse_count         = excluded.reuse_count,
            reused_entry_ids    = excluded.reused_entry_ids,
            reused_entry_names  = excluded.reused_entry_names,
            audited_at          = excluded.audited_at;
        """
        sqlite3_exec(db, "BEGIN;", nil, nil, nil)
        var stmt: OpaquePointer?
        defer {
            sqlite3_finalize(stmt)
            sqlite3_exec(db, "COMMIT;", nil, nil, nil)
        }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }
        let enc = JSONEncoder()
        for r in records {
            sqlite3_reset(stmt)
            sqlite3_bind_text(stmt, 1,  r.entryID.uuidString, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt,  2,  r.isWeak     ? 1 : 0)
            sqlite3_bind_int(stmt,  3,  r.isReused   ? 1 : 0)
            sqlite3_bind_int(stmt,  4,  r.isOutdated ? 1 : 0)
            if let s = r.strengthRaw        { sqlite3_bind_int(stmt, 5, Int32(s)) }
            else                            { sqlite3_bind_null(stmt, 5) }
            if let d = r.daysSinceRotation  { sqlite3_bind_int(stmt, 6, Int32(d)) }
            else                            { sqlite3_bind_null(stmt, 6) }
            sqlite3_bind_int(stmt,  7,  Int32(r.reuseCount))
            let idsJSON   = (try? enc.encode(r.reusedEntryIDs.map { $0.uuidString })).flatMap { String(data: $0, encoding: .utf8) }
            let namesJSON = (try? enc.encode(r.reusedEntryNames)).flatMap { String(data: $0, encoding: .utf8) }
            bindOptional(stmt, index: 8, value: idsJSON)
            bindOptional(stmt, index: 9, value: namesJSON)
            sqlite3_bind_text(stmt, 10, iso8601(r.auditedAt), -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
        }
    }

    /// Returns the most recent `changed_at` date per entry from `password_history`,
    /// in a single GROUP BY query — used by the health audit to determine rotation age.
    func fetchLatestPasswordChangeDates() -> [UUID: Date] {
        let sql = "SELECT entry_id, MAX(changed_at) FROM password_history GROUP BY entry_id;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [:] }
        var result: [UUID: Date] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idStr   = col(stmt, 0), let id   = UUID(uuidString: idStr),
                  let dateStr = col(stmt, 1), let date = fromISO8601(dateStr) else { continue }
            result[id] = date
        }
        return result
    }

    func fetchAllAuditRecords() -> [AuditRecord] {
        let sql = """
        SELECT entry_id, is_weak, is_reused, is_outdated, strength_raw, days_since_rotation,
               reuse_count, reused_entry_ids, reused_entry_names, audited_at,
               hibp_breach_count, hibp_checked_at
        FROM password_audit;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }

        var results: [AuditRecord] = []
        let dec = JSONDecoder()
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idStr = col(stmt, 0), let entryID = UUID(uuidString: idStr) else { continue }
            let isWeak     = sqlite3_column_int(stmt, 1) != 0
            let isReused   = sqlite3_column_int(stmt, 2) != 0
            let isOutdated = sqlite3_column_int(stmt, 3) != 0
            let strengthRaw: Int? = sqlite3_column_type(stmt, 4) != SQLITE_NULL
                ? Int(sqlite3_column_int(stmt, 4)) : nil
            let daysSince: Int? = sqlite3_column_type(stmt, 5) != SQLITE_NULL
                ? Int(sqlite3_column_int(stmt, 5)) : nil
            let reuseCount = Int(sqlite3_column_int(stmt, 6))
            let reusedIDs: [UUID] = col(stmt, 7).flatMap { $0.data(using: .utf8) }.flatMap {
                try? dec.decode([String].self, from: $0)
            }?.compactMap { UUID(uuidString: $0) } ?? []
            let reusedNames: [String] = col(stmt, 8).flatMap { $0.data(using: .utf8) }.flatMap {
                try? dec.decode([String].self, from: $0)
            } ?? []
            guard let dateStr = col(stmt, 9), let date = fromISO8601(dateStr) else { continue }
            let hibpCount: Int? = sqlite3_column_type(stmt, 10) != SQLITE_NULL
                ? Int(sqlite3_column_int(stmt, 10)) : nil
            let hibpCheckedAt: Date? = col(stmt, 11).flatMap { fromISO8601($0) }
            results.append(AuditRecord(
                entryID: entryID, isWeak: isWeak, isReused: isReused, isOutdated: isOutdated,
                strengthRaw: strengthRaw, daysSinceRotation: daysSince, reuseCount: reuseCount,
                reusedEntryIDs: reusedIDs, reusedEntryNames: reusedNames, auditedAt: date,
                hibpBreachCount: hibpCount, hibpCheckedAt: hibpCheckedAt
            ))
        }
        return results
    }

    /// Deletes audit rows whose entry_id has no matching row in entries.
    /// Removes cross-vault contamination left by a vault-switch bug.
    func purgeOrphanedAuditRecords() {
        let sql = "DELETE FROM password_audit WHERE entry_id NOT IN (SELECT id FROM entries);"
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    func fetchAuditRecord(for entryID: UUID) -> AuditRecord? {
        let sql = """
        SELECT is_weak, is_reused, is_outdated, strength_raw, days_since_rotation,
               reuse_count, reused_entry_ids, reused_entry_names, audited_at,
               hibp_breach_count, hibp_checked_at
        FROM password_audit WHERE entry_id = ?;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        sqlite3_bind_text(stmt, 1, entryID.uuidString, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }

        let isWeak     = sqlite3_column_int(stmt, 0) != 0
        let isReused   = sqlite3_column_int(stmt, 1) != 0
        let isOutdated = sqlite3_column_int(stmt, 2) != 0
        let strengthRaw: Int? = sqlite3_column_type(stmt, 3) != SQLITE_NULL
            ? Int(sqlite3_column_int(stmt, 3)) : nil
        let daysSince: Int? = sqlite3_column_type(stmt, 4) != SQLITE_NULL
            ? Int(sqlite3_column_int(stmt, 4)) : nil
        let reuseCount = Int(sqlite3_column_int(stmt, 5))

        let dec = JSONDecoder()
        let reusedIDs: [UUID] = col(stmt, 6).flatMap { $0.data(using: .utf8) }.flatMap {
            try? dec.decode([String].self, from: $0)
        }?.compactMap { UUID(uuidString: $0) } ?? []
        let reusedNames: [String] = col(stmt, 7).flatMap { $0.data(using: .utf8) }.flatMap {
            try? dec.decode([String].self, from: $0)
        } ?? []

        guard let dateStr = col(stmt, 8), let date = fromISO8601(dateStr) else { return nil }

        let hibpCount: Int? = sqlite3_column_type(stmt, 9) != SQLITE_NULL
            ? Int(sqlite3_column_int(stmt, 9)) : nil
        let hibpCheckedAt: Date? = col(stmt, 10).flatMap { fromISO8601($0) }

        return AuditRecord(
            entryID: entryID, isWeak: isWeak, isReused: isReused, isOutdated: isOutdated,
            strengthRaw: strengthRaw, daysSinceRotation: daysSince, reuseCount: reuseCount,
            reusedEntryIDs: reusedIDs, reusedEntryNames: reusedNames, auditedAt: date,
            hibpBreachCount: hibpCount, hibpCheckedAt: hibpCheckedAt
        )
    }

    /// Persists the HIBP check result for an entry. Creates a stub audit row if one
    /// doesn't exist yet (so the result is stored even before a full audit runs).
    func saveHIBPResult(for entryID: UUID, breachCount: Int) {
        let now = iso8601(Date())
        let upsertSQL = """
        INSERT INTO password_audit
            (entry_id, is_weak, is_reused, is_outdated, reuse_count, audited_at,
             hibp_breach_count, hibp_checked_at)
        VALUES (?, 0, 0, 0, 0, ?, ?, ?)
        ON CONFLICT(entry_id) DO UPDATE SET
            hibp_breach_count = excluded.hibp_breach_count,
            hibp_checked_at   = excluded.hibp_checked_at;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, upsertSQL, -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_text(stmt, 1, entryID.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, now, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt,  3, Int32(breachCount))
        sqlite3_bind_text(stmt, 4, now, -1, SQLITE_TRANSIENT)
        sqlite3_step(stmt)
    }

    func deleteAuditRecord(for entryID: UUID) {
        let sql = "DELETE FROM password_audit WHERE entry_id = ?;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_text(stmt, 1, entryID.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_step(stmt)
    }

    // MARK: - V0 → V1 one-shot migration

    // MARK: - Helpers

    private func execute(_ sql: String) {
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    private func bindEntry(_ stmt: OpaquePointer?, entry: Entry) {
        sqlite3_bind_text(stmt, 1,  entry.id.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2,  entry.name, -1, SQLITE_TRANSIENT)
        bindOptional(stmt, index: 3, value: entry.username)
        bindOptional(stmt, index: 4, value: entry.website)           // first URL, legacy compat
        bindOptional(stmt, index: 5, value: entry.encryptedPassword)
        bindOptional(stmt, index: 6, value: entry.encryptedNote)
        bindOptional(stmt, index: 7, value: entry.encryptedCardNumber)
        bindOptional(stmt, index: 8, value: entry.encryptedCardExpiry)
        bindOptional(stmt, index: 9, value: entry.encryptedCardCVV)
        sqlite3_bind_text(stmt, 10, entry.entryType.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 11, iso8601(entry.createdAt), -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 12, iso8601(entry.updatedAt), -1, SQLITE_TRANSIENT)
        bindOptional(stmt, index: 13, value: encodeWebsites(entry.websites))
        bindOptional(stmt, index: 14, value: entry.encryptedPreviousPassword)
        bindOptional(stmt, index: 15, value: entry.encryptedTOTPSecret)
        sqlite3_bind_int(stmt, 16, entry.isFavorite ? 1 : 0)
        bindOptional(stmt, index: 17, value: entry.passkeyRelyingPartyId)
        bindOptional(stmt, index: 18, value: entry.encryptedPasskeyCredentialId)
        bindOptional(stmt, index: 19, value: entry.encryptedPasskeyUserHandle)
        bindOptional(stmt, index: 20, value: entry.encryptedCardPin)
        bindOptional(stmt, index: 21, value: entry.deletedAt.map(iso8601))
    }

    private func bindOptional(_ stmt: OpaquePointer?, index: Int32, value: String?) {
        if let v = value {
            sqlite3_bind_text(stmt, index, v, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func col(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard let ptr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: ptr)
    }

    private func rowToEntry(_ stmt: OpaquePointer?) -> Entry? {
        guard
            let idStr      = col(stmt, 0).flatMap({ UUID(uuidString: $0) }),
            let name       = col(stmt, 1),
            let typeStr    = col(stmt, 9),
            let type       = EntryType(rawValue: typeStr),
            let createdStr = col(stmt, 10),
            let updatedStr = col(stmt, 11),
            let created    = fromISO8601(createdStr),
            let updated    = fromISO8601(updatedStr)
        else { return nil }

        // col(12): websites JSON array — fall back to legacy col(3) website string
        let websites: [String]
        if let json = col(stmt, 12), !json.isEmpty {
            websites = decodeWebsites(json)
        } else if let legacy = col(stmt, 3), !legacy.isEmpty {
            websites = [legacy]
        } else {
            websites = []
        }

        return Entry(
            id: idStr,
            name: name,
            username: col(stmt, 2),
            websites: websites,
            encryptedPassword: col(stmt, 4),
            encryptedPreviousPassword: col(stmt, 13),
            encryptedNote: col(stmt, 5),
            encryptedCardNumber: col(stmt, 6),
            encryptedCardExpiry: col(stmt, 7),
            encryptedCardCVV: col(stmt, 8),
            encryptedCardPin: col(stmt, 19),
            encryptedTOTPSecret: col(stmt, 14),
            passkeyRelyingPartyId: col(stmt, 16),
            encryptedPasskeyCredentialId: col(stmt, 17),
            encryptedPasskeyUserHandle: col(stmt, 18),
            entryType: type,
            isFavorite: sqlite3_column_int(stmt, 15) != 0,
            createdAt: created,
            updatedAt: updated,
            deletedAt: col(stmt, 20).flatMap(fromISO8601)
        )
    }

    // MARK: - Websites JSON helpers

    private func encodeWebsites(_ websites: [String]) -> String? {
        let nonempty = websites.map { $0.trimmingCharacters(in: .whitespaces) }
                               .filter { !$0.isEmpty }
        guard !nonempty.isEmpty else { return nil }
        return try? String(data: JSONEncoder().encode(nonempty), encoding: .utf8)
    }

    private func decodeWebsites(_ json: String) -> [String] {
        guard let data = json.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([String].self, from: data)) ?? []
    }

    // MARK: - Date helpers

    private let iso8601Formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private func iso8601(_ date: Date) -> String {
        iso8601Formatter.string(from: date)
    }

    private func fromISO8601(_ str: String) -> Date? {
        iso8601Formatter.date(from: str)
    }
}
