import Foundation
import SQLite3
import CryptoKit

// SQLITE_TRANSIENT is a C macro and doesn't bridge to Swift automatically
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

extension Notification.Name {
    static let databaseDidOpen = Notification.Name("databaseDidOpen")
}

// MARK: - DatabaseError

enum DatabaseError: LocalizedError {
    case cannotOpenDatabase(String)
    case queryFailed(String)
    case iCloudUnavailable
    case migrationFailed

    var errorDescription: String? {
        switch self {
        case .cannotOpenDatabase(let msg): return "Impossible d'ouvrir la base: \(msg)"
        case .queryFailed(let msg):        return "Erreur SQL: \(msg)"
        case .iCloudUnavailable:           return "iCloud non disponible — stockage local utilisé"
        case .migrationFailed:             return "Échec de la migration de base"
        }
    }
}

// MARK: - DatabaseManager

final class DatabaseManager {

    static let shared = DatabaseManager()
    private var db: OpaquePointer?
    private let dbName = "mypwdtool.sqlite"
    private static let vaultPathKey     = "vaultPath"
    private static let vaultBookmarkKey = "vaultBookmark"

    /// The URL of the currently open vault file.
    private(set) var currentVaultURL: URL?

    /// True when a database connection is active.
    var isOpen: Bool { db != nil }

    /// Tracked so we can stop security-scoped access when closing.
    private var securityScopedURL: URL?

    private init() {}

    // MARK: - Open / Setup

    private func isInICloud(_ url: URL) -> Bool {
        // Heuristique simple: présence de "Mobile Documents" (macOS) ou "/Library/Mobile Documents" (iOS)
        // Plus fiable: FileManager.default.isUbiquitousItem(at:) mais sur un fichier pas encore créé, ça peut être faux.
        return url.path.contains("Mobile Documents")
    }
    
    /// Ouvre le vault à `url`.
    /// `persist: true` uniquement si l'utilisateur a choisi ce vault explicitement
    /// (via le file picker dans Settings). Les URLs auto-détectées ne sont jamais persistées
    /// pour éviter les URLs stales qui causent des NOMEM au prochain lancement.
    func open(at url: URL, persist: Bool = false) throws {
        close()

        // Acquire security-scoped access for sandbox-external URLs
        // (startAccessingSecurityScopedResource returns false for non-scoped URLs — harmless).
        if url.startAccessingSecurityScopedResource() {
            securityScopedURL = url
        }

        guard sqlite3_open(url.path, &db) == SQLITE_OK else {
            let msg = String(cString: sqlite3_errmsg(db))
            securityScopedURL?.stopAccessingSecurityScopedResource()
            securityScopedURL = nil
            throw DatabaseError.cannotOpenDatabase(msg)
        }

        do {
            // mmap_size=0 : désactive le memory-mapped I/O.
            // Indispensable pour les fichiers iCloud "cloud-only" : un mmap sur
            // un tel fichier fait renvoyer SQLITE_NOMEM par SQLite.
            execute("PRAGMA mmap_size=0;")
            // temp_store=MEMORY : évite des fichiers temp dans le dossier iCloud.
            execute("PRAGMA temp_store=MEMORY;")

            if isInICloud(url) {
                // DELETE évite les -wal/-shm qu'iCloud syncerait séparément.
                execute("PRAGMA journal_mode=DELETE;")
                execute("PRAGMA synchronous=FULL;")
            } else {
                execute("PRAGMA journal_mode=WAL;")
                execute("PRAGMA synchronous=NORMAL;")
            }
            execute("PRAGMA foreign_keys=ON;")
            try createTables()
        } catch {
            close()
            throw error
        }

        currentVaultURL = url
        if persist {
            saveVaultReference(url)
        }
        NotificationCenter.default.post(name: .databaseDidOpen, object: nil)
    }

    /// Ferme le vault courant et ouvre celui à `url` (choix explicite de l'utilisateur).
    func switchVault(to url: URL) throws {
        try open(at: url, persist: true)
    }

    func close() {
        if db != nil {
            sqlite3_close(db)
            db = nil
        }
        securityScopedURL?.stopAccessingSecurityScopedResource()
        securityScopedURL = nil
    }

    // MARK: - Vault URL helpers

    func openAsync() async throws {
        // Effacer toute URL auto-sauvegardée par l'ancienne logique (avant persist:false).
        // Seules les URLs choisies explicitement par l'utilisateur (via Settings) doivent rester.
        if let savedPath = UserDefaults.standard.string(forKey: DatabaseManager.vaultPathKey) {
            let savedURL = URL(fileURLWithPath: savedPath)
            let isStaleLocal = savedURL.path == defaultLocalDatabaseURL().path
            let isStaleICloud = isInICloud(savedURL)
            if isStaleLocal || isStaleICloud {
                print("[DB] openAsync: effacement URL stale = \(savedPath)")
                UserDefaults.standard.removeObject(forKey: DatabaseManager.vaultPathKey)
            }
        }

        let url = try await resolveVaultURL()
        print("[DB] openAsync: url résolue = \(url.path)")

        if isInICloud(url) {
            await waitForLocalAvailability(of: url)
        }
        do {
            try open(at: url)     // persist: false → URL auto-détectée, pas sauvegardée
            print("[DB] openAsync: ouverture réussie à \(url.path)")
        } catch {
            print("[DB] openAsync: échec (\(error)), iCloud=\(isInICloud(url))")
            guard isInICloud(url) else { throw error }
            // iCloud a échoué → fallback local (pas sauvegardé non plus,
            // pour retenter iCloud au prochain lancement).
            let local = defaultLocalDatabaseURL()
            print("[DB] openAsync: fallback local → \(local.path)")
            try open(at: local)
        }
    }

    /// Si le fichier iCloud existe mais n'est pas encore téléchargé localement,
    /// déclenche le téléchargement et attend jusqu'à 10 secondes.
    private func waitForLocalAvailability(of url: URL) async {
        guard FileManager.default.fileExists(atPath: url.path) else { return }

        let keys: Set<URLResourceKey> = [.ubiquitousItemDownloadingStatusKey]
        let isLocal = { () -> Bool in
            let rv = try? url.resourceValues(forKeys: keys)
            return rv?.ubiquitousItemDownloadingStatus == .current
        }

        guard !isLocal() else { return }

        try? FileManager.default.startDownloadingUbiquitousItem(at: url)

        for _ in 0..<20 {   // 20 × 500 ms = 10 s max
            try? await Task.sleep(for: .milliseconds(500))
            if isLocal() { return }
        }
        // Après 10 s on tente quand même l'ouverture (peut fonctionner ou échouer proprement).
    }

    private func resolveVaultURL() async throws -> URL {
        // 1) si l'utilisateur a déjà choisi un vault (ou déjà ouvert), on garde
        if let saved = loadSavedVaultURL() {
            print("[DB] resolveVaultURL: URL sauvegardée trouvée = \(saved.path)")
            return saved
        }

        // 2) sinon iCloud si dispo
        if let iCloud = try? await defaultICloudDatabaseURL() {
            print("[DB] resolveVaultURL: iCloud URL = \(iCloud.path)")
            return iCloud
        }

        // 3) fallback local
        let local = defaultLocalDatabaseURL()
        print("[DB] resolveVaultURL: fallback local = \(local.path)")
        return local
    }
    
    /// Persists a user-chosen vault URL. On macOS uses a security-scoped bookmark
    /// so that the sandbox allows SQLite to create journal/WAL sibling files.
    private func saveVaultReference(_ url: URL) {
        #if os(macOS)
        if let bookmark = try? url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            UserDefaults.standard.set(bookmark, forKey: DatabaseManager.vaultBookmarkKey)
            UserDefaults.standard.removeObject(forKey: DatabaseManager.vaultPathKey)
            return
        }
        #endif
        // iOS / bookmark creation failed → save plain path
        UserDefaults.standard.set(url.path, forKey: DatabaseManager.vaultPathKey)
    }

    private func loadSavedVaultURL() -> URL? {
        #if os(macOS)
        // Prefer security-scoped bookmark (survives sandbox resets)
        if let bookmarkData = UserDefaults.standard.data(forKey: DatabaseManager.vaultBookmarkKey) {
            var isStale = false
            if let url = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                if isStale, let refreshed = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
                    UserDefaults.standard.set(refreshed, forKey: DatabaseManager.vaultBookmarkKey)
                }
                return FileManager.default.fileExists(atPath: url.path) ? url : nil
            }
            UserDefaults.standard.removeObject(forKey: DatabaseManager.vaultBookmarkKey)
        }
        #endif
        guard let path = UserDefaults.standard.string(forKey: DatabaseManager.vaultPathKey) else { return nil }
        let url = URL(fileURLWithPath: path)
        return FileManager.default.fileExists(atPath: path) ? url : nil
    }
    
    private func defaultICloudDatabaseURL() async throws -> URL {
        // Appel hors main thread via actor
        return try await ICloudVaultService.shared.vaultDatabaseURL(dbName: dbName)
    }
    
    private func defaultLocalDatabaseURL() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent(dbName)
    }


    // MARK: - Schema

    private func createTables() throws {
        let sql = """
        CREATE TABLE IF NOT EXISTS settings (
            key   TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS entries (
            id                   TEXT PRIMARY KEY,
            name                 TEXT NOT NULL,
            username             TEXT,
            website              TEXT,
            encrypted_password   TEXT,
            encrypted_note       TEXT,
            encrypted_card_number TEXT,
            encrypted_card_expiry TEXT,
            encrypted_card_cvv    TEXT,
            entry_type           TEXT NOT NULL DEFAULT 'login',
            created_at           TEXT NOT NULL,
            updated_at           TEXT NOT NULL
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
             entry_type, created_at, updated_at)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?);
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
            entry_type = ?, created_at = ?, updated_at = ?
        WHERE id = ?;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(db)))
        }

        // Bind all fields except id first (columns 1-11), then id at 12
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
        sqlite3_bind_text(stmt, 12, entry.id.uuidString, -1, SQLITE_TRANSIENT)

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

    // MARK: - Re-encryption (master password change)

    /// Re-encrypts ALL encrypted fields in the database from oldKey to newKey.
    func reEncryptAll(oldKey: SymmetricKey, newKey: SymmetricKey) throws {
        let entries = try fetchAllEntries()

        sqlite3_exec(db, "BEGIN TRANSACTION;", nil, nil, nil)

        do {
            for entry in entries {
                var updated = entry

                if let enc = entry.encryptedPassword {
                    updated.encryptedPassword = try CryptoManager.reEncrypt(enc, oldKey: oldKey, newKey: newKey)
                }
                if let enc = entry.encryptedNote {
                    updated.encryptedNote = try CryptoManager.reEncrypt(enc, oldKey: oldKey, newKey: newKey)
                }
                if let enc = entry.encryptedCardNumber {
                    updated.encryptedCardNumber = try CryptoManager.reEncrypt(enc, oldKey: oldKey, newKey: newKey)
                }
                if let enc = entry.encryptedCardExpiry {
                    updated.encryptedCardExpiry = try CryptoManager.reEncrypt(enc, oldKey: oldKey, newKey: newKey)
                }
                if let enc = entry.encryptedCardCVV {
                    updated.encryptedCardCVV = try CryptoManager.reEncrypt(enc, oldKey: oldKey, newKey: newKey)
                }
                try updateEntry(updated)
            }

            // Re-encrypt password history
            let historySql = "SELECT id, encrypted_password FROM password_history;"
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            if sqlite3_prepare_v2(db, historySql, -1, &stmt, nil) == SQLITE_OK {
                while sqlite3_step(stmt) == SQLITE_ROW {
                    guard
                        let histId = col(stmt, 0),
                        let enc    = col(stmt, 1),
                        let newEnc = try? CryptoManager.reEncrypt(enc, oldKey: oldKey, newKey: newKey)
                    else { continue }
                    let updateSql = "UPDATE password_history SET encrypted_password = ? WHERE id = ?;"
                    var upStmt: OpaquePointer?
                    defer { sqlite3_finalize(upStmt) }
                    if sqlite3_prepare_v2(db, updateSql, -1, &upStmt, nil) == SQLITE_OK {
                        sqlite3_bind_text(upStmt, 1, newEnc, -1, SQLITE_TRANSIENT)
                        sqlite3_bind_text(upStmt, 2, histId, -1, SQLITE_TRANSIENT)
                        sqlite3_step(upStmt)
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
            let idStr  = col(stmt, 0).flatMap({ UUID(uuidString: $0) }),
            let name   = col(stmt, 1),
            let typeStr = col(stmt, 9),
            let type   = EntryType(rawValue: typeStr),
            let createdStr = col(stmt, 10),
            let updatedStr = col(stmt, 11),
            let created = fromISO8601(createdStr),
            let updated = fromISO8601(updatedStr)
        else { return nil }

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
            updatedAt: updated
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
