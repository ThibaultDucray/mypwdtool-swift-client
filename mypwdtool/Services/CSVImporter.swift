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

        // Parse header (strip UTF-8 BOM if present)
        var firstLine = lines.removeFirst()
        if firstLine.hasPrefix("\u{FEFF}") { firstLine = String(firstLine.dropFirst()) }
        let headers = parseCSVRow(firstLine).map { $0.lowercased().trimmingCharacters(in: .whitespaces) }
        print("[CSV] headers détectés: \(headers)")
        let idx = try columnIndices(from: headers)
        print("[CSV] colonnes: name=\(idx.name) website=\(String(describing: idx.website)) username=\(String(describing: idx.username)) password=\(String(describing: idx.password)) note=\(String(describing: idx.note))")
        print("[CSV] lignes de données: \(lines.count)")

        var entries: [Entry] = []

        for (lineNum, line) in lines.enumerated() {
            let cols = parseCSVRow(line)
            print("[CSV] ligne \(lineNum): \(cols.count) colonnes, name='\(cols.count > idx.name ? cols[idx.name] : "?")'")
            guard cols.count >= (idx.name + 1) else { continue }

            let name = col(cols, idx.name)
            guard !name.isEmpty else { continue }

            let username    = idx.username.map { col(cols, $0) }
            let website     = idx.website.map  { col(cols, $0) }
            let rawPassword = idx.password.map { col(cols, $0) }
            let rawNote     = idx.note.map     { col(cols, $0) }

            let encPassword = try rawPassword.flatMap { $0.isEmpty ? nil : $0 }.map {
                try encryptOrThrow($0, key: key, line: lineNum)
            }
            let encNote = try rawNote.flatMap { $0.isEmpty ? nil : $0 }.map {
                try encryptOrThrow($0, key: key, line: lineNum)
            }

            let entry = Entry(
                name: name,
                username: username?.isEmpty == false ? username : nil,
                website: website?.isEmpty == false ? website : nil,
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

    private static func encryptOrThrow(_ s: String, key: SymmetricKey, line: Int) throws -> String {
        do {
            return try CryptoManager.encrypt(s, key: key)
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
