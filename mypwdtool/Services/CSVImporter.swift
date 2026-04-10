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

/// Parses a CSV with columns (header row required, case-insensitive):
///   Title, Url, Username, Password, Notes
/// "Title" is the only mandatory column.
struct CSVImporter {

    /// Imports entries from CSV data, encrypts sensitive fields with the provided key.
    static func importEntries(from data: Data, key: SymmetricKey, vaultID: UUID) throws -> [Entry] {
        guard var csv = String(data: data, encoding: .utf8) else {
            throw CSVImportError.invalidFormat("Encodage non UTF-8")
        }
        // Strip UTF-8 BOM and normalize line endings (\r\n and \r → \n)
        if csv.hasPrefix("\u{FEFF}") { csv = String(csv.dropFirst()) }
        csv = csv.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")

        var rows = parseCSV(csv)
        rows = rows.filter { !$0.isEmpty && !($0.count == 1 && $0[0].isEmpty) }

        guard !rows.isEmpty else {
            throw CSVImportError.invalidFormat("Fichier vide")
        }

        let headers = rows.removeFirst().map { $0.lowercased().trimmingCharacters(in: .whitespaces) }
        print("[CSV] headers détectés: \(headers)")
        let idx = try columnIndices(from: headers)
        print("[CSV] colonnes: name=\(idx.name) website=\(String(describing: idx.website)) username=\(String(describing: idx.username)) password=\(String(describing: idx.password)) note=\(String(describing: idx.note))")
        print("[CSV] lignes de données: \(rows.count)")

        var entries: [Entry] = []

        for (lineNum, cols) in rows.enumerated() {
            print("[CSV] ligne \(lineNum): \(cols.count) colonnes, name='\(cols.count > idx.name ? cols[idx.name] : "?")'")
            guard cols.count >= (idx.name + 1) else { continue }

            let name = col(cols, idx.name)
            guard !name.isEmpty else { continue }

            let username    = idx.username.map { col(cols, $0) }
            let website     = idx.website.map  { col(cols, $0) }
            let rawPassword = idx.password.map { col(cols, $0) }
            let rawNote     = idx.note.map     { col(cols, $0) }

            let entryID = UUID()

            let encPassword = try rawPassword.flatMap { $0.isEmpty ? nil : $0 }.map {
                try encryptOrThrow($0, key: key, vaultID: vaultID, entryID: entryID, field: "password", line: lineNum)
            }
            let encNote = try rawNote.flatMap { $0.isEmpty ? nil : $0 }.map {
                try encryptOrThrow($0, key: key, vaultID: vaultID, entryID: entryID, field: "note", line: lineNum)
            }

            let entry = Entry(
                id: entryID,
                name: name,
                username: username?.isEmpty == false ? username : nil,
                websites: website.flatMap { $0.isEmpty ? nil : [$0] } ?? [],
                encryptedPassword: encPassword,
                encryptedNote: encNote,
                entryType: .login
            )
            entries.append(entry)
        }

        print("[CSV] entrées créées: \(entries.count)")
        return entries
    }

    // MARK: - Private helpers

    private static func encryptOrThrow(_ s: String, key: SymmetricKey,
                                       vaultID: UUID, entryID: UUID, field: String,
                                       line: Int) throws -> String {
        do {
            return try CryptoManager.encrypt(s, key: key,
                aad: CryptoManager.aad(vaultID: vaultID, entryID: entryID, fieldName: field))
        } catch {
            throw CSVImportError.encryptionFailed
        }
    }

    private struct ColumnIndices {
        var name: Int
        var website: Int?
        var username: Int?
        var password: Int?
        var note: Int?
    }

    private static func columnIndices(from headers: [String]) throws -> ColumnIndices {
        // Accepted aliases (case-insensitive, already lowercased by caller)
        func find(_ candidates: String...) -> Int? { headers.firstIndex(where: { candidates.contains($0) }) }

        guard let nameIdx = find("title", "name") else {
            throw CSVImportError.invalidFormat("Colonne 'Title' manquante")
        }
        return ColumnIndices(
            name:     nameIdx,
            website:  find("url", "website", "uri"),
            username: find("username", "login", "user"),
            password: find("password", "pwd"),
            note:     find("notes", "note", "comment", "comments")
        )
    }

    private static func col(_ cols: [String], _ idx: Int) -> String {
        idx < cols.count ? cols[idx] : ""
    }

    /// RFC 4180-compliant CSV parser. Handles quoted fields with embedded commas,
    /// newlines, and escaped quotes (""). Returns one array of fields per row.
    static func parseCSV(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var fields: [String] = []
        var current = ""
        var inQuotes = false
        var i = text.startIndex

        while i < text.endIndex {
            let c = text[i]
            if inQuotes {
                if c == "\"" {
                    let next = text.index(after: i)
                    if next < text.endIndex && text[next] == "\"" {
                        current.append("\"")   // escaped ""
                        i = text.index(after: next)
                        continue
                    } else {
                        inQuotes = false
                    }
                } else {
                    current.append(c)          // newlines inside quotes are kept
                }
            } else {
                switch c {
                case "\"":
                    inQuotes = true
                case ",":
                    fields.append(current)
                    current = ""
                case "\n":
                    fields.append(current)
                    rows.append(fields)
                    fields = []
                    current = ""
                default:
                    current.append(c)
                }
            }
            i = text.index(after: i)
        }
        // last row (no trailing newline)
        fields.append(current)
        if !fields.isEmpty { rows.append(fields) }
        return rows
    }
}
