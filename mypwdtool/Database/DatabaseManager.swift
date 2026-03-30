import Foundation
import SQLite3
import CryptoKit
import Combine
// SQLITE_TRANSIENT is a C macro and doesn't bridge to Swift automatically
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

extension Notification.Name {
    static let databaseDidOpen = Notification.Name("databaseDidOpen")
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

final class DatabaseManager: ObservableObject {

    static let shared = DatabaseManager()
    private var db: OpaquePointer?

    // Key for the DIRECTORY security-scoped bookmark (grants SQLite journal access)
    private static let vaultDirBookmarkKey = "vaultDirBookmark"
    // Key for the full vault file path (used alongside the directory bookmark)
    private static let vaultPathKey        = "vaultPath"
    // Legacy key — kept for migration from older sessions
    private static let vaultBookmarkKey    = "vaultBookmark"

    @Published private(set) var isOpen: Bool = false

    /// The URL of the currently open vault file.
    private(set) var currentVaultURL: URL?

    /// The security-scoped resource being accessed (file or directory).
    private var securityScopedURL: URL?

    private init() {}

    // MARK: - Public API

    /// Called on launch: opens the vault saved from a previous session.
    /// Pass readOnly: true in extension contexts to avoid holding write locks.
    @discardableResult
    func openSavedVault(readOnly: Bool = false) -> Bool {
        #if os(macOS)
        // Directory-bookmark approach (current): access the parent directory so
        // SQLite can create -journal sibling files within the sandbox.
        if let dirData = UserDefaults.standard.data(forKey: DatabaseManager.vaultDirBookmarkKey),
           let filePath = UserDefaults.standard.string(forKey: DatabaseManager.vaultPathKey) {
            var stale = false
            if let secDirURL = try? URL(
                resolvingBookmarkData: dirData,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            ) {
                if stale, let refreshed = try? secDirURL.bookmarkData(
                    options: .withSecurityScope,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                ) {
                    UserDefaults.standard.set(refreshed, forKey: DatabaseManager.vaultDirBookmarkKey)
                }
                // Derive the file URL from the resolved security-scoped directory URL.
                // Using the stored plain path with sqlite3_open can fail with SQLITE_READONLY
                // if the OS canonical path of the resolved bookmark differs from the stored
                // string (common with iCloud Drive symlinks).
                let filename = URL(fileURLWithPath: filePath).lastPathComponent
                let fileURL  = secDirURL.appendingPathComponent(filename)
                guard FileManager.default.fileExists(atPath: fileURL.path) else { return false }
                do {
                    try openWithDirectoryAccess(fileURL: fileURL, dirURL: secDirURL, readOnly: readOnly)
                    return true
                } catch {
                    print("[DB] openSavedVault failed: \(error)")
                    return false
                }
            }
            // Stale/broken bookmark — clear and fall through
            UserDefaults.standard.removeObject(forKey: DatabaseManager.vaultDirBookmarkKey)
        }

        // Legacy: file-level bookmark from a previous version
        if let fileData = UserDefaults.standard.data(forKey: DatabaseManager.vaultBookmarkKey) {
            var stale = false
            if let secURL = try? URL(
                resolvingBookmarkData: fileData,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            ) {
                if FileManager.default.fileExists(atPath: secURL.path) {
                    do {
                        try openWithFileAccess(secURL, readOnly: readOnly)
                        return true
                    } catch {
                        print("[DB] openSavedVault (legacy) failed: \(error)")
                    }
                }
            }
            UserDefaults.standard.removeObject(forKey: DatabaseManager.vaultBookmarkKey)
        }
        #endif

        // iOS: try restoring via the folder bookmark saved when the vault was created/picked
        #if os(iOS)
        if let dirData = UserDefaults.standard.data(forKey: DatabaseManager.vaultDirBookmarkKey),
           let filePath = UserDefaults.standard.string(forKey: DatabaseManager.vaultPathKey) {
            var stale = false
            if let folderURL = try? URL(
                resolvingBookmarkData: dirData,
                bookmarkDataIsStale: &stale
            ) {
                if stale, let refreshed = try? folderURL.bookmarkData(
                    options: .minimalBookmark,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                ) {
                    UserDefaults.standard.set(refreshed, forKey: DatabaseManager.vaultDirBookmarkKey)
                }
                let fileURL = URL(fileURLWithPath: filePath)
                guard FileManager.default.fileExists(atPath: filePath) else { return false }
                close()
                if folderURL.startAccessingSecurityScopedResource() {
                    securityScopedURL = folderURL
                }
                do {
                    try openCore(at: fileURL, readOnly: readOnly)
                    return true
                } catch {
                    securityScopedURL?.stopAccessingSecurityScopedResource()
                    securityScopedURL = nil
                    print("[DB] openSavedVault iOS (bookmark) failed: \(error)")
                    return false
                }
            }
            UserDefaults.standard.removeObject(forKey: DatabaseManager.vaultDirBookmarkKey)
        }

        // File-level bookmark: used when the vault was opened via fileImporter (not folder picker)
        if let fileData = UserDefaults.standard.data(forKey: DatabaseManager.vaultBookmarkKey) {
            var stale = false
            if let fileURL = try? URL(
                resolvingBookmarkData: fileData,
                bookmarkDataIsStale: &stale
            ) {
                if stale, let refreshed = try? fileURL.bookmarkData(
                    options: .minimalBookmark,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                ) {
                    UserDefaults.standard.set(refreshed, forKey: DatabaseManager.vaultBookmarkKey)
                }
                guard FileManager.default.fileExists(atPath: fileURL.path) else {
                    UserDefaults.standard.removeObject(forKey: DatabaseManager.vaultBookmarkKey)
                    return false
                }
                close()
                if fileURL.startAccessingSecurityScopedResource() {
                    securityScopedURL = fileURL
                }
                do {
                    try openCore(at: fileURL, readOnly: readOnly)
                    return true
                } catch {
                    securityScopedURL?.stopAccessingSecurityScopedResource()
                    securityScopedURL = nil
                    print("[DB] openSavedVault iOS (file bookmark) failed: \(error)")
                    return false
                }
            }
            UserDefaults.standard.removeObject(forKey: DatabaseManager.vaultBookmarkKey)
        }
        #endif

        // Plain path fallback (app-container vaults or last resort)
        if let path = UserDefaults.standard.string(forKey: DatabaseManager.vaultPathKey) {
            let url = URL(fileURLWithPath: path)
            guard FileManager.default.fileExists(atPath: path) else { return false }
            do {
                try openCore(at: url, readOnly: readOnly)
                return true
            } catch {
                print("[DB] openSavedVault failed: \(error)")
                return false
            }
        }

        // App Group vault copy — used by extension processes.
        // Extensions are sandboxed and cannot open iCloud Drive paths directly.
        // The main app copies the vault file here via copyVaultToAppGroup() on each
        // successful write-mode open and on every close().
        if let appGroupURL = DatabaseManager.appGroupVaultURL,
           FileManager.default.fileExists(atPath: appGroupURL.path) {
            do {
                try openCore(at: appGroupURL, readOnly: readOnly)
                return true
            } catch {
                print("[DB] openSavedVault (App Group copy) failed: \(error)")
                return false
            }
        }

        return false
    }

    /// Creates a new vault (or opens existing) at a URL from NSSavePanel / NSOpenPanel.
    /// On iOS, pass the folder URL from UIDocumentPickerViewController (security-scoped
    /// access already started by the picker delegate).
    func createVault(at panelURL: URL, folderURL: URL? = nil) throws {
        try openFromPanelURL(panelURL, folderURL: folderURL)
    }

    /// Switches to a different vault (user-chosen in Settings).
    func switchVault(to panelURL: URL, folderURL: URL? = nil) throws {
        try openFromPanelURL(panelURL, folderURL: folderURL)
    }

    private func openFromPanelURL(_ panelURL: URL, folderURL: URL? = nil) throws {
        #if os(macOS)
        let dirURL = panelURL.deletingLastPathComponent()

        // Ensure the vault file exists so it (and its directory) can be bookmarked.
        if !FileManager.default.fileExists(atPath: panelURL.path) {
            FileManager.default.createFile(atPath: panelURL.path, contents: nil)
        }

        // Bookmark the PARENT DIRECTORY while powerbox access is active.
        // A directory security-scoped bookmark grants read-write access to all
        // files within it, including -journal sibling files created by SQLite.
        if let dirBookmark = try? dirURL.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            UserDefaults.standard.set(dirBookmark, forKey: DatabaseManager.vaultDirBookmarkKey)
            UserDefaults.standard.set(panelURL.path, forKey: DatabaseManager.vaultPathKey)
            UserDefaults.standard.removeObject(forKey: DatabaseManager.vaultBookmarkKey)
            // Sync the plain path to App Group immediately so the AutoFill extension
            // can find the vault without depending on a successful write-mode open.
            syncToAppGroup()

            var stale = false
            if let secDirURL = try? URL(
                resolvingBookmarkData: dirBookmark,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            ) {
                // Use URL derived from the resolved security-scoped dir URL (not the
                // raw panel URL) so the sandbox canonical path matches the file access.
                let fileURL = secDirURL.appendingPathComponent(panelURL.lastPathComponent)
                try openWithDirectoryAccess(fileURL: fileURL, dirURL: secDirURL)
                return
            }
        }
        // macOS bookmark creation failed: save plain path and open directly
        UserDefaults.standard.set(panelURL.path, forKey: DatabaseManager.vaultPathKey)
        try openCore(at: panelURL)

        #else
        // iOS: if the caller provides a folder URL (from UIDocumentPickerViewController),
        // security-scoped access is already active. Persist a bookmark so we can
        // re-access the folder on subsequent launches.
        if let folder = folderURL {
            if !FileManager.default.fileExists(atPath: panelURL.path) {
                FileManager.default.createFile(atPath: panelURL.path, contents: nil)
            }

            // Bookmark the folder while we still hold security-scoped access.
            if let bookmark = try? folder.bookmarkData(
                options: .minimalBookmark,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ) {
                UserDefaults.standard.set(bookmark, forKey: DatabaseManager.vaultDirBookmarkKey)
                UserDefaults.standard.set(panelURL.path, forKey: DatabaseManager.vaultPathKey)
            }

            // Adopt the security-scoped URL so close() stops access properly.
            close()
            securityScopedURL = folder
            do {
                try openCore(at: panelURL)
            } catch {
                folder.stopAccessingSecurityScopedResource()
                securityScopedURL = nil
                throw error
            }
            return
        }

        // Fallback: existing vault opened via fileImporter (security-scoped access already
        // started by the caller). Save a file-level bookmark for future launches.
        if let fileBookmark = try? panelURL.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            UserDefaults.standard.set(fileBookmark, forKey: DatabaseManager.vaultBookmarkKey)
            UserDefaults.standard.removeObject(forKey: DatabaseManager.vaultDirBookmarkKey)
        }
        UserDefaults.standard.set(panelURL.path, forKey: DatabaseManager.vaultPathKey)

        // Adopt the security-scoped URL so close() stops access properly.
        close()
        securityScopedURL = panelURL
        do {
            try openCore(at: panelURL)
        } catch {
            securityScopedURL?.stopAccessingSecurityScopedResource()
            securityScopedURL = nil
            throw error
        }
        #endif
    }

    // Opens the DB after starting security-scoped access on the parent directory.
    private func openWithDirectoryAccess(fileURL: URL, dirURL: URL, readOnly: Bool = false) throws {
        close()
        let accessed = dirURL.startAccessingSecurityScopedResource()
        if accessed { securityScopedURL = dirURL }
        do {
            try openCore(at: fileURL, readOnly: readOnly)
        } catch {
            if accessed {
                dirURL.stopAccessingSecurityScopedResource()
                securityScopedURL = nil
            }
            throw error
        }
    }

    // Opens the DB after starting security-scoped access on the file itself (legacy).
    private func openWithFileAccess(_ url: URL, readOnly: Bool = false) throws {
        close()
        if url.startAccessingSecurityScopedResource() {
            securityScopedURL = url
        }
        do {
            try openCore(at: url, readOnly: readOnly)
        } catch {
            securityScopedURL?.stopAccessingSecurityScopedResource()
            securityScopedURL = nil
            throw error
        }
    }

    // Core open: assumes security-scoped access already started if needed.
    // Pass readOnly: true in extension contexts to avoid holding write locks.
    private func openCore(at url: URL, readOnly: Bool = false) throws {
        let flags: Int32 = readOnly
            ? SQLITE_OPEN_READONLY
            : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE

        // iCloud Drive (~/Library/Mobile Documents/) is managed by the FileProvider daemon,
        // which intercepts open(2) O_RDWR and fcntl(F_WRLCK) unless the process has
        // signalled write intent through NSFileCoordinator. NSOpenPanel does this
        // automatically; the security-scoped bookmark restore path does not. Calling
        // coordinate(writingItemAt:) with an empty block primes FileProvider so that the
        // subsequent sqlite3_open_v2 call can acquire the write lock.
        if !readOnly {
            var coordError: NSError?
            NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &coordError) { _ in }
        }

        let opened = sqlite3_open_v2(url.path, &db, flags, nil)
        guard opened == SQLITE_OK else {
            let msg = String(cString: sqlite3_errmsg(db))
            throw DatabaseError.cannotOpenDatabase(msg)
        }
        // Confirm the database is actually writable (FileProvider can silently cause
        // sqlite3_open_v2 to fall back to read-only even when SQLITE_OK is returned).
        if !readOnly && sqlite3_db_readonly(db, nil) != 0 {
            sqlite3_close(db)
            db = nil
            throw DatabaseError.cannotOpenDatabase("La base s'est ouverte en lecture seule (iCloud Drive). Réouvrez le coffre via le sélecteur de fichiers.")
        }
        do {
            execute("PRAGMA mmap_size=0;")
            execute("PRAGMA temp_store=MEMORY;")
            // MEMORY journal: no -journal sibling file is created, which avoids
            // sandbox permission errors when the vault is in iCloud Drive or Dropbox.
            execute("PRAGMA journal_mode=MEMORY;")
            execute("PRAGMA synchronous=FULL;")
            execute("PRAGMA foreign_keys=ON;")
            if !readOnly { try createTables() }
        } catch {
            sqlite3_close(db)
            db = nil
            throw error
        }
        currentVaultURL = url
        isOpen = true
        if !readOnly {
            syncToAppGroup()
            copyVaultToAppGroup()
        }
        NotificationCenter.default.post(name: .databaseDidOpen, object: nil)
    }

    /// URL of the vault snapshot kept in the shared App Group container.
    /// AutoFill extensions read from here — they cannot access iCloud Drive directly.
    static var appGroupVaultURL: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: AppGroup.suiteName)?
            .appendingPathComponent("mptvault_extension.mpt")
    }

    /// Copies the open vault file into the App Group container so extensions can read it.
    /// Called after every successful write-mode open and before every close.
    private func copyVaultToAppGroup() {
        guard
            let src = currentVaultURL,
            let dst = DatabaseManager.appGroupVaultURL,
            src != dst
        else { return }
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
            try fm.copyItem(at: src, to: dst)
        } catch {
            print("[DB] copyVaultToAppGroup failed: \(error)")
        }
    }

    /// Copies the current vault location from UserDefaults.standard to the App Group
    /// container so the AutoFill extensions can find the vault file.
    private func syncToAppGroup() {
        let src = UserDefaults.standard
        let dst = AppGroup.defaults
        let dataKeys   = [DatabaseManager.vaultDirBookmarkKey, DatabaseManager.vaultBookmarkKey]
        let stringKeys = [DatabaseManager.vaultPathKey]
        for key in dataKeys   {
            if let v = src.data(forKey: key)   { dst.set(v, forKey: key) }
            else                               { dst.removeObject(forKey: key) }
        }
        for key in stringKeys {
            if let v = src.string(forKey: key) { dst.set(v, forKey: key) }
            else                               { dst.removeObject(forKey: key) }
        }
    }

    func close() {
        if db != nil {
            sqlite3_close(db)
            db = nil
            // Snapshot the vault for extension reads while security-scoped access
            // is still active (must happen before stopAccessingSecurityScopedResource).
            copyVaultToAppGroup()
        }
        securityScopedURL?.stopAccessingSecurityScopedResource()
        securityScopedURL = nil
        currentVaultURL = nil
        isOpen = false
    }

    // MARK: - Vault reference persistence

    var isVaultConfigured: Bool {
        #if os(macOS)
        if UserDefaults.standard.data(forKey: DatabaseManager.vaultDirBookmarkKey) != nil { return true }
        if UserDefaults.standard.data(forKey: DatabaseManager.vaultBookmarkKey) != nil { return true }
        #endif
        return UserDefaults.standard.string(forKey: DatabaseManager.vaultPathKey) != nil
    }

    // Kept for legacy SourceKit compat — not used in new flow
    private func loadSavedVaultURL() -> URL? {
        if let path = UserDefaults.standard.string(forKey: DatabaseManager.vaultPathKey) {
            let url = URL(fileURLWithPath: path)
            return FileManager.default.fileExists(atPath: path) ? url : nil
        }
        return nil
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
            id                    TEXT PRIMARY KEY,
            name                  TEXT NOT NULL,
            username              TEXT,
            website               TEXT,
            encrypted_password    TEXT,
            encrypted_note        TEXT,
            encrypted_card_number TEXT,
            encrypted_card_expiry TEXT,
            encrypted_card_cvv    TEXT,
            entry_type            TEXT NOT NULL DEFAULT 'login',
            created_at            TEXT NOT NULL,
            updated_at            TEXT NOT NULL,
            crypto_version        INTEGER NOT NULL DEFAULT 0
        );

        CREATE TABLE IF NOT EXISTS password_history (
            id                 TEXT PRIMARY KEY,
            entry_id           TEXT NOT NULL,
            encrypted_password TEXT NOT NULL,
            changed_at         TEXT NOT NULL,
            FOREIGN KEY (entry_id) REFERENCES entries(id) ON DELETE CASCADE
        );
        """

        if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }

        // Add crypto_version column to entries if upgrading from an older schema
        // (CREATE TABLE IF NOT EXISTS won't add new columns to existing tables)
        sqlite3_exec(db,
            "ALTER TABLE entries ADD COLUMN crypto_version INTEGER NOT NULL DEFAULT 0;",
            nil, nil, nil)
        // Add new v1 tables to existing databases that predate them
        for ddl in [
            "CREATE TABLE IF NOT EXISTS vault (vault_id TEXT PRIMARY KEY, schema_version INTEGER NOT NULL DEFAULT 1, created_at TEXT NOT NULL, updated_at TEXT NOT NULL);",
            "CREATE TABLE IF NOT EXISTS vault_kdf (vault_id TEXT NOT NULL PRIMARY KEY, kdf_algorithm TEXT NOT NULL DEFAULT 'PBKDF2_SHA256', kdf_salt BLOB NOT NULL, kdf_iterations INTEGER NOT NULL DEFAULT 400000, FOREIGN KEY (vault_id) REFERENCES vault(vault_id));",
            "CREATE TABLE IF NOT EXISTS vault_keys (vault_id TEXT NOT NULL PRIMARY KEY, wrapped_dek BLOB NOT NULL, updated_at TEXT NOT NULL, FOREIGN KEY (vault_id) REFERENCES vault(vault_id));"
        ] {
            sqlite3_exec(db, ddl, nil, nil, nil)
        }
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

    // MARK: - Entries CRUD

    func insertEntry(_ entry: Entry) throws {
        let sql = """
        INSERT INTO entries
            (id, name, username, website, encrypted_password, encrypted_note,
             encrypted_card_number, encrypted_card_expiry, encrypted_card_cvv,
             entry_type, created_at, updated_at, crypto_version)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?);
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
            entry_type = ?, created_at = ?, updated_at = ?, crypto_version = ?
        WHERE id = ?;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }

        sqlite3_bind_text(stmt, 1,  entry.name, -1, SQLITE_TRANSIENT)
        bindOptional(stmt, index: 2, value: entry.username)
        bindOptional(stmt, index: 3, value: entry.website)
        bindOptional(stmt, index: 4, value: entry.encryptedPassword)
        bindOptional(stmt, index: 5, value: entry.encryptedNote)
        bindOptional(stmt, index: 6, value: entry.encryptedCardNumber)
        bindOptional(stmt, index: 7, value: entry.encryptedCardExpiry)
        bindOptional(stmt, index: 8, value: entry.encryptedCardCVV)
        sqlite3_bind_text(stmt, 9,  entry.entryType.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 10, iso8601(entry.createdAt), -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 11, iso8601(entry.updatedAt), -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt,  12, Int32(entry.cryptoVersion))
        sqlite3_bind_text(stmt, 13, entry.id.uuidString, -1, SQLITE_TRANSIENT)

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

    // MARK: - Password History

    func insertPasswordHistory(_ history: PasswordHistoryEntry) throws {
        let sql = """
        INSERT INTO password_history (id, entry_id, encrypted_password, changed_at)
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

    // MARK: - V0 → V1 one-shot migration

    /// Re-encrypts all entry fields from the v0 key (KEK=MP-derived) to the v1 DEK with AAD.
    /// Called once after the first unlock of a v0 vault. Sets crypto_version=1 on each entry.
    func migrateEntriesV0toV1(v0Key: SymmetricKey, dek: SymmetricKey, vaultID: UUID) throws {
        let entries = try fetchAllEntries()

        sqlite3_exec(db, "BEGIN TRANSACTION;", nil, nil, nil)
        do {
            for entry in entries {
                guard entry.cryptoVersion == 0 else { continue }
                var updated = entry

                if let enc = entry.encryptedPassword {
                    let plain = try CryptoManager.decrypt(enc, key: v0Key)
                    updated.encryptedPassword = try CryptoManager.encryptV1(plain, key: dek,
                        aad: CryptoManager.aad(vaultID: vaultID, entryID: entry.id, fieldName: "password"))
                }
                if let enc = entry.encryptedNote {
                    let plain = try CryptoManager.decrypt(enc, key: v0Key)
                    updated.encryptedNote = try CryptoManager.encryptV1(plain, key: dek,
                        aad: CryptoManager.aad(vaultID: vaultID, entryID: entry.id, fieldName: "note"))
                }
                if let enc = entry.encryptedCardNumber {
                    let plain = try CryptoManager.decrypt(enc, key: v0Key)
                    updated.encryptedCardNumber = try CryptoManager.encryptV1(plain, key: dek,
                        aad: CryptoManager.aad(vaultID: vaultID, entryID: entry.id, fieldName: "card_number"))
                }
                if let enc = entry.encryptedCardExpiry {
                    let plain = try CryptoManager.decrypt(enc, key: v0Key)
                    updated.encryptedCardExpiry = try CryptoManager.encryptV1(plain, key: dek,
                        aad: CryptoManager.aad(vaultID: vaultID, entryID: entry.id, fieldName: "card_expiry"))
                }
                if let enc = entry.encryptedCardCVV {
                    let plain = try CryptoManager.decrypt(enc, key: v0Key)
                    updated.encryptedCardCVV = try CryptoManager.encryptV1(plain, key: dek,
                        aad: CryptoManager.aad(vaultID: vaultID, entryID: entry.id, fieldName: "card_cvv"))
                }
                updated.cryptoVersion = 1
                try updateEntry(updated)
            }

            // Migrate password_history blobs
            let histSQL = "SELECT id, entry_id, encrypted_password FROM password_history;"
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            if sqlite3_prepare_v2(db, histSQL, -1, &stmt, nil) == SQLITE_OK {
                while sqlite3_step(stmt) == SQLITE_ROW {
                    guard
                        let histIDStr  = col(stmt, 0),
                        let entryIDStr = col(stmt, 1),
                        let entryUUID  = UUID(uuidString: entryIDStr),
                        let enc        = col(stmt, 2),
                        let plain      = try? CryptoManager.decrypt(enc, key: v0Key)
                    else { continue }
                    let newEnc = try CryptoManager.encryptV1(plain, key: dek,
                        aad: CryptoManager.aad(vaultID: vaultID, entryID: entryUUID, fieldName: "password_history"))
                    let upSQL = "UPDATE password_history SET encrypted_password = ? WHERE id = ?;"
                    var up: OpaquePointer?
                    defer { sqlite3_finalize(up) }
                    if sqlite3_prepare_v2(db, upSQL, -1, &up, nil) == SQLITE_OK {
                        sqlite3_bind_text(up, 1, newEnc, -1, SQLITE_TRANSIENT)
                        sqlite3_bind_text(up, 2, histIDStr, -1, SQLITE_TRANSIENT)
                        sqlite3_step(up)
                    }
                }
            }

            sqlite3_exec(db, "COMMIT;", nil, nil, nil)
        } catch {
            sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            throw error
        }
    }

    // MARK: - Helpers

    private func execute(_ sql: String) {
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    private func bindEntry(_ stmt: OpaquePointer?, entry: Entry) {
        sqlite3_bind_text(stmt, 1,  entry.id.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2,  entry.name, -1, SQLITE_TRANSIENT)
        bindOptional(stmt, index: 3, value: entry.username)
        bindOptional(stmt, index: 4, value: entry.website)
        bindOptional(stmt, index: 5, value: entry.encryptedPassword)
        bindOptional(stmt, index: 6, value: entry.encryptedNote)
        bindOptional(stmt, index: 7, value: entry.encryptedCardNumber)
        bindOptional(stmt, index: 8, value: entry.encryptedCardExpiry)
        bindOptional(stmt, index: 9, value: entry.encryptedCardCVV)
        sqlite3_bind_text(stmt, 10, entry.entryType.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 11, iso8601(entry.createdAt), -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 12, iso8601(entry.updatedAt), -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt,  13, Int32(entry.cryptoVersion))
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

        let cryptoVersion = Int(sqlite3_column_int(stmt, 12))

        return Entry(
            id: idStr,
            name: name,
            username: col(stmt, 2),
            website: col(stmt, 3),
            encryptedPassword: col(stmt, 4),
            encryptedNote: col(stmt, 5),
            encryptedCardNumber: col(stmt, 6),
            encryptedCardExpiry: col(stmt, 7),
            encryptedCardCVV: col(stmt, 8),
            entryType: type,
            createdAt: created,
            updatedAt: updated,
            cryptoVersion: cryptoVersion
        )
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
