import Foundation
import Combine
import CryptoKit

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

@MainActor
final class EntryDetailViewModel: ObservableObject {

    // MARK: - Mode

    enum Mode { case create, edit(Entry) }

    // MARK: - Form fields (plain text, in memory only)

    @Published var name: String = ""
    @Published var username: String = ""
    @Published var website: String = ""
    @Published var password: String = ""
    @Published var note: String = ""
    @Published var entryType: EntryType = .login

    // Card fields
    @Published var cardNumber: String = ""
    @Published var cardExpiry: String = ""
    @Published var cardCVV: String = ""

    // UI State
    @Published var showPassword: Bool = false
    @Published var showCVV: Bool = false
    @Published var generatedPassword: String = ""
    @Published var errorMessage: String?
    @Published var isSaved: Bool = false

    // History (decrypted for display)
    @Published var passwordHistory: [(date: Date, password: String)] = []

    private let mode: Mode
    private let db = DatabaseManager.shared
    private var originalEntry: Entry?

    var isNewEntry: Bool {
        if case .create = mode { return true }
        return false
    }

    // MARK: - Init

    init(mode: Mode) {
        self.mode = mode
        if case .edit(let entry) = mode {
            originalEntry = entry
            populateFields(from: entry)
        }
    }

    // MARK: - Populate from existing entry

    private func populateFields(from entry: Entry) {
        guard let key = MasterPasswordManager.shared.key else { return }
        name      = entry.name
        username  = entry.username ?? ""
        website   = entry.website ?? ""
        entryType = entry.entryType

        password  = (try? entry.encryptedPassword.flatMap { try CryptoManager.decrypt($0, key: key) }) ?? ""
        note      = (try? entry.encryptedNote.flatMap     { try CryptoManager.decrypt($0, key: key) }) ?? ""
        cardNumber = (try? entry.encryptedCardNumber.flatMap { try CryptoManager.decrypt($0, key: key) }) ?? ""
        cardExpiry = (try? entry.encryptedCardExpiry.flatMap { try CryptoManager.decrypt($0, key: key) }) ?? ""
        cardCVV    = (try? entry.encryptedCardCVV.flatMap    { try CryptoManager.decrypt($0, key: key) }) ?? ""

        loadPasswordHistory(entryId: entry.id)
    }

    // MARK: - Save

    func save() {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else {
            errorMessage = "Le nom est obligatoire"
            return
        }
        guard let key = MasterPasswordManager.shared.key else {
            errorMessage = "Vault verrouillé"
            return
        }

        do {
            let encPassword    = try encryptIfNotEmpty(password, key: key)
            let encNote        = try encryptIfNotEmpty(note,     key: key)
            let encCardNumber  = try encryptIfNotEmpty(cardNumber, key: key)
            let encCardExpiry  = try encryptIfNotEmpty(cardExpiry, key: key)
            let encCardCVV     = try encryptIfNotEmpty(cardCVV,    key: key)

            switch mode {
            case .create:
                let entry = Entry(
                    name: name.trimmingCharacters(in: .whitespaces),
                    username: nullIfEmpty(username),
                    website: nullIfEmpty(website),
                    encryptedPassword: encPassword,
                    encryptedNote: encNote,
                    encryptedCardNumber: encCardNumber,
                    encryptedCardExpiry: encCardExpiry,
                    encryptedCardCVV: encCardCVV,
                    entryType: entryType
                )
                try db.insertEntry(entry)

            case .edit(let existing):
                // If password changed, archive old password in history
                let oldDecryptedPassword = (try? existing.encryptedPassword.flatMap { try CryptoManager.decrypt($0, key: key) })
                let newPassword = nullIfEmpty(password)
                if oldDecryptedPassword != newPassword, let oldEnc = existing.encryptedPassword {
                    let hist = PasswordHistoryEntry(entryId: existing.id, encryptedPassword: oldEnc)
                    try db.insertPasswordHistory(hist)
                }

                var updated = existing
                updated.name              = name.trimmingCharacters(in: .whitespaces)
                updated.username          = nullIfEmpty(username)
                updated.website           = nullIfEmpty(website)
                updated.encryptedPassword = encPassword
                updated.encryptedNote     = encNote
                updated.encryptedCardNumber = encCardNumber
                updated.encryptedCardExpiry = encCardExpiry
                updated.encryptedCardCVV    = encCardCVV
                updated.entryType         = entryType
                updated.updatedAt         = Date()
                try db.updateEntry(updated)
            }

            isSaved = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Password Generator

    func generatePassword() {
        let pwd = PasswordGenerator.generate()
        generatedPassword = pwd
        password = pwd
    }

    // MARK: - Copy helpers

    func copyToClipboard(_ text: String) {
#if canImport(UIKit)
        UIPasteboard.general.string = text
#elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
#endif
    }

    func copyPassword()  { copyToClipboard(password) }
    func copyUsername()  { copyToClipboard(username) }
    func copyWebsite()   { copyToClipboard(website) }
    func copyCardNumber(){ copyToClipboard(cardNumber) }

    // MARK: - Password History

    private func loadPasswordHistory(entryId: UUID) {
        guard let key = MasterPasswordManager.shared.key else { return }
        let rawHistory = (try? db.fetchPasswordHistory(for: entryId)) ?? []
        passwordHistory = rawHistory.compactMap { h in
            guard let pwd = try? CryptoManager.decrypt(h.encryptedPassword, key: key) else { return nil }
            return (date: h.changedAt, password: pwd)
        }
    }

    // MARK: - Private helpers

    private func encryptIfNotEmpty(_ text: String, key: SymmetricKey) throws -> String? {
        guard !text.isEmpty else { return nil }
        return try CryptoManager.encrypt(text, key: key)
    }

    private func nullIfEmpty(_ text: String) -> String? {
        text.trimmingCharacters(in: .whitespaces).isEmpty ? nil : text.trimmingCharacters(in: .whitespaces)
    }
}
