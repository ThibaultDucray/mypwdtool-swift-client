import Foundation
import CryptoKit

// MARK: - CSVImportError

enum CSVImportError: LocalizedError {
    case noKey
    case invalidFormat(String)
    case encryptionFailed

    var errorDescription: String? {
        switch self {
        case .noKey:                return "Vault locked — unlock first"
        case .invalidFormat(let m): return "Invalid CSV format: \(m)"
        case .encryptionFailed:     return "Encryption failed during import"
        }
    }
}

// MARK: - CSVImportResult

struct CSVImportResult {
    let entries: [Entry]
    let skipped: Int       // rows without a name AND password
    let totpImported: Int  // entries that got a TOTP secret from OTPAuth / login_totp column
    var imported: Int { entries.count }
}

// MARK: - CSVImporter

/// Imports passwords from browser/manager CSV exports.
///
/// Supported formats (auto-detected by header fingerprinting):
///   • Chrome / Edge   — name, url, username, password
///   • Firefox         — url, username, password, httpRealm, …
///   • Safari          — Title, URL, Username, Password, Notes, OTPAuth
///   • 1Password       — Title, Website, Username, Password, Notes, Type
///   • Bitwarden       — name, login_uri, login_username, login_password, login_totp, …
///   • Generic         — any combination of the aliases below
struct CSVImporter {

    static func importEntries(from data: Data,
                              key: SymmetricKey,
                              vaultID: UUID) throws -> CSVImportResult {
        guard var csv = String(data: data, encoding: .utf8) else {
            throw CSVImportError.invalidFormat("Non-UTF-8 encoding")
        }
        if csv.hasPrefix("\u{FEFF}") { csv = String(csv.dropFirst()) }
        csv = csv
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r",   with: "\n")

        var rows = parseCSV(csv)
        rows = rows.filter { !$0.isEmpty && !($0.count == 1 && $0[0].isEmpty) }

        guard !rows.isEmpty else {
            throw CSVImportError.invalidFormat("Empty file")
        }

        let headers = rows.removeFirst().map {
            $0.lowercased().trimmingCharacters(in: .whitespaces)
        }
        let idx = try columnIndices(from: headers)

        var entries:      [Entry] = []
        var skipped       = 0
        var totpImported  = 0

        for (lineNum, cols) in rows.enumerated() {
            guard cols.count >= (idx.name + 1) else { skipped += 1; continue }

            let name        = col(cols, idx.name)
            let rawPassword = idx.password.map { col(cols, $0) } ?? ""

            // Skip entirely empty rows
            guard !name.isEmpty || !rawPassword.isEmpty else { skipped += 1; continue }
            let entryName = name.isEmpty ? (idx.website.map { col(cols, $0) } ?? "Imported") : name

            let username  = idx.username.map { col(cols, $0) }
            let website   = idx.website.map  { col(cols, $0) }
            let rawNote   = idx.note.map     { col(cols, $0) }
            let rawTOTP   = idx.totp.map     { col(cols, $0) }

            let entryID = UUID()

            let encPassword = try rawPassword.isEmpty ? nil :
                encryptOrThrow(rawPassword, key: key, vaultID: vaultID,
                               entryID: entryID, field: "password", line: lineNum)
            let encNote = try (rawNote.flatMap { $0.isEmpty ? nil : $0 }).map {
                try encryptOrThrow($0, key: key, vaultID: vaultID,
                                   entryID: entryID, field: "note", line: lineNum)
            }

            // Resolve TOTP secret: handles both otpauth:// URIs and raw base32
            var encTOTP: String? = nil
            if let raw = rawTOTP, !raw.isEmpty {
                let secret: String
                if raw.lowercased().hasPrefix("otpauth://") {
                    secret = OTPAuthParser.secret(from: raw) ?? raw
                } else {
                    secret = raw.uppercased()
                        .replacingOccurrences(of: " ", with: "")
                        .replacingOccurrences(of: "-", with: "")
                }
                if !secret.isEmpty {
                    encTOTP = try encryptOrThrow(secret, key: key, vaultID: vaultID,
                                                 entryID: entryID, field: "totp_secret", line: lineNum)
                    totpImported += 1
                }
            }

            let entry = Entry(
                id:                 entryID,
                name:               entryName,
                username:           username?.isEmpty == false ? username : nil,
                websites:           website.flatMap { $0.isEmpty ? nil : [$0] } ?? [],
                encryptedPassword:  encPassword,
                encryptedNote:      encNote,
                encryptedTOTPSecret: encTOTP,
                entryType:          .login
            )
            entries.append(entry)
        }

        return CSVImportResult(entries: entries, skipped: skipped, totpImported: totpImported)
    }

    // MARK: - Private helpers

    private static func encryptOrThrow(_ s: String, key: SymmetricKey,
                                       vaultID: UUID, entryID: UUID,
                                       field: String, line: Int) throws -> String {
        do {
            return try CryptoManager.encrypt(s, key: key,
                aad: CryptoManager.aad(vaultID: vaultID, entryID: entryID, fieldName: field))
        } catch {
            throw CSVImportError.encryptionFailed
        }
    }

    private struct ColumnIndices {
        var name:     Int
        var website:  Int?
        var username: Int?
        var password: Int?
        var note:     Int?
        var totp:     Int?
    }

    private static func columnIndices(from headers: [String]) throws -> ColumnIndices {
        func find(_ candidates: String...) -> Int? {
            headers.firstIndex(where: { candidates.contains($0) })
        }

        // "name" covers Chrome, Bitwarden; "title" covers Safari, 1Password, generic
        guard let nameIdx = find("title", "name") else {
            throw CSVImportError.invalidFormat("Missing name/title column")
        }

        return ColumnIndices(
            name:     nameIdx,
            // url / website / login_uri (Bitwarden) / uri (generic)
            website:  find("url", "website", "login_uri", "uri"),
            // username / login_username (Bitwarden) / user / login
            username: find("username", "login_username", "user", "login"),
            // password / login_password (Bitwarden) / pwd
            password: find("password", "login_password", "pwd"),
            // notes / note / comment(s)
            note:     find("notes", "note", "comment", "comments"),
            // otpauth (Safari) / login_totp (Bitwarden) / totp / otp
            totp:     find("otpauth", "login_totp", "totp", "otp")
        )
    }

    private static func col(_ cols: [String], _ idx: Int) -> String {
        idx < cols.count ? cols[idx].trimmingCharacters(in: .whitespaces) : ""
    }

    // MARK: - RFC 4180 CSV parser

    /// Handles quoted fields with embedded commas, newlines, and escaped quotes ("").
    static func parseCSV(_ text: String) -> [[String]] {
        var rows:    [[String]] = []
        var fields:  [String]  = []
        var current  = ""
        var inQuotes = false
        var i = text.startIndex

        while i < text.endIndex {
            let c = text[i]
            if inQuotes {
                if c == "\"" {
                    let next = text.index(after: i)
                    if next < text.endIndex && text[next] == "\"" {
                        current.append("\"")
                        i = text.index(after: next)
                        continue
                    } else {
                        inQuotes = false
                    }
                } else {
                    current.append(c)
                }
            } else {
                switch c {
                case "\"": inQuotes = true
                case ",":
                    fields.append(current); current = ""
                case "\n":
                    fields.append(current); rows.append(fields)
                    fields = []; current = ""
                default:
                    current.append(c)
                }
            }
            i = text.index(after: i)
        }
        fields.append(current)
        if !fields.isEmpty { rows.append(fields) }
        return rows
    }
}
