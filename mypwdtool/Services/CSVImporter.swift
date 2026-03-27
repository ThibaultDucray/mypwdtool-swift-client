import Foundation
import CryptoKit

// MARK: - CSVImportError

enum CSVImportError: LocalizedError {
    case noKey
    case invalidFormat(String)
    case encryptionFailed

    var errorDescription: String? {
        switch self {
        case .noKey:               return "Vault verrouillé — déverrouillez d'abord"
        case .invalidFormat(let m): return "Format CSV invalide: \(m)"
        case .encryptionFailed:    return "Échec du chiffrement lors de l'import"
        }
    }
}

// MARK: - CSVImporter

/// Parses a CSV with columns: name, username, password, note, [password_history (;-separated)]
/// All optional except `name`.
struct CSVImporter {

    /// Expected CSV header (case-insensitive)
    static let expectedHeaders = ["name", "username", "password", "note", "password_history"]

    /// Imports entries from CSV data, encrypts sensitive fields with the provided key.
    static func importEntries(from data: Data, key: SymmetricKey) throws -> [Entry] {
        guard let csv = String(data: data, encoding: .utf8) else {
            throw CSVImportError.invalidFormat("Encodage non UTF-8")
        }

        var lines = csv.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard !lines.isEmpty else {
            throw CSVImportError.invalidFormat("Fichier vide")
        }

        // Parse header
        let headers = parseCSVRow(lines.removeFirst()).map { $0.lowercased() }
        let idx = try columnIndices(from: headers)

        var entries: [Entry] = []

        for (lineNum, line) in lines.enumerated() {
            let cols = parseCSVRow(line)
            guard cols.count >= (idx.name + 1) else { continue }

            let name = col(cols, idx.name)
            guard !name.isEmpty else { continue }

            let username    = idx.username.map    { col(cols, $0) }
            let rawPassword = idx.password.map    { col(cols, $0) }
            let rawNote     = idx.note.map        { col(cols, $0) }
            let rawHistory  = idx.history.map     { col(cols, $0) }

            let encPassword = try rawPassword.flatMap { $0.isEmpty ? nil : $0 }.map {
                try encryptOrThrow($0, key: key, line: lineNum)
            }
            let encNote = try rawNote.flatMap { $0.isEmpty ? nil : $0 }.map {
                try encryptOrThrow($0, key: key, line: lineNum)
            }

            let entry = Entry(
                name: name,
                username: username?.isEmpty == false ? username : nil,
                encryptedPassword: encPassword,
                encryptedNote: encNote,
                entryType: .login
            )
            entries.append(entry)

            // History entries
            if let rawH = rawHistory, !rawH.isEmpty {
                // History passwords separated by ";"
                let histPasswords = rawH.components(separatedBy: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                for hp in histPasswords {
                    let encHp = try encryptOrThrow(hp, key: key, line: lineNum)
                    let hist = PasswordHistoryEntry(entryId: entry.id, encryptedPassword: encHp)
                    try DatabaseManager.shared.insertPasswordHistory(hist)
                }
            }
        }

        return entries
    }

    // MARK: - Private helpers

    private static func encryptOrThrow(_ s: String, key: SymmetricKey, line: Int) throws -> String {
        do {
            return try CryptoManager.encrypt(s, key: key)
        } catch {
            throw CSVImportError.encryptionFailed
        }
    }

    private struct ColumnIndices {
        var name: Int
        var username: Int?
        var password: Int?
        var note: Int?
        var history: Int?
    }

    private static func columnIndices(from headers: [String]) throws -> ColumnIndices {
        guard let nameIdx = headers.firstIndex(of: "name") else {
            throw CSVImportError.invalidFormat("Colonne 'name' manquante")
        }
        return ColumnIndices(
            name:     nameIdx,
            username: headers.firstIndex(of: "username"),
            password: headers.firstIndex(of: "password"),
            note:     headers.firstIndex(of: "note"),
            history:  headers.firstIndex(of: "password_history")
        )
    }

    private static func col(_ cols: [String], _ idx: Int) -> String {
        idx < cols.count ? cols[idx] : ""
    }

    /// Minimal RFC 4180-compliant CSV row parser (handles quoted fields with commas/newlines inside).
    static func parseCSVRow(_ row: String) -> [String] {
        var fields: [String] = []
        var current = ""
        var inQuotes = false
        var i = row.startIndex

        while i < row.endIndex {
            let c = row[i]
            if inQuotes {
                if c == "\"" {
                    let next = row.index(after: i)
                    if next < row.endIndex && row[next] == "\"" {
                        current.append("\"")
                        i = row.index(after: next)
                        continue
                    } else {
                        inQuotes = false
                    }
                } else {
                    current.append(c)
                }
            } else {
                if c == "\"" {
                    inQuotes = true
                } else if c == "," {
                    fields.append(current)
                    current = ""
                } else {
                    current.append(c)
                }
            }
            i = row.index(after: i)
        }
        fields.append(current)
        return fields
    }
}
