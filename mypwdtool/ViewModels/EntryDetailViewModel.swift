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
    @Published var savedEntryID: UUID?

    // Changelog
    @Published var createdAt: Date?
    @Published var updatedAt: Date?

    // History (decrypted for display)
    @Published var passwordHistory: [(date: Date, password: String)] = []

    // Audit
    @Published var auditRecord: AuditRecord? = nil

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

        password   = (try? entry.encryptedPassword.flatMap  { try decryptField($0, entry: entry, field: "password",     key: key) }) ?? ""
        note       = (try? entry.encryptedNote.flatMap      { try decryptField($0, entry: entry, field: "note",         key: key) }) ?? ""
        cardNumber = (try? entry.encryptedCardNumber.flatMap { try decryptField($0, entry: entry, field: "card_number",  key: key) }) ?? ""
        cardExpiry = (try? entry.encryptedCardExpiry.flatMap { try decryptField($0, entry: entry, field: "card_expiry",  key: key) }) ?? ""
        cardCVV    = (try? entry.encryptedCardCVV.flatMap    { try decryptField($0, entry: entry, field: "card_cvv",     key: key) }) ?? ""

        createdAt = entry.createdAt
        updatedAt = entry.updatedAt

        loadPasswordHistory(entryId: entry.id)
        loadAuditRecord(entryId: entry.id)
    }

    // MARK: - Save

    func save() {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else {
            errorMessage = String(localized: "Name is required")
            return
        }
        guard let key = MasterPasswordManager.shared.key else {
            errorMessage = String(localized: "Vault locked")
            return
        }

        do {
            guard let vaultID = db.vaultID else {
                errorMessage = String(localized: "Vault not initialized")
                return
            }
            // New entries always use a fresh UUID so we can build AAD before insert
            let targetID: UUID
            if case .edit(let existing) = mode { targetID = existing.id } else { targetID = UUID() }

            let encPassword   = try encryptFieldIfNotEmpty(password,    entryID: targetID, vaultID: vaultID, field: "password",    key: key)
            let encNote       = try encryptFieldIfNotEmpty(note,        entryID: targetID, vaultID: vaultID, field: "note",        key: key)
            let encCardNumber = try encryptFieldIfNotEmpty(cardNumber,  entryID: targetID, vaultID: vaultID, field: "card_number", key: key)
            let encCardExpiry = try encryptFieldIfNotEmpty(cardExpiry,  entryID: targetID, vaultID: vaultID, field: "card_expiry", key: key)
            let encCardCVV    = try encryptFieldIfNotEmpty(cardCVV,     entryID: targetID, vaultID: vaultID, field: "card_cvv",    key: key)

            switch mode {
            case .create:
                let entry = Entry(
                    id: targetID,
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
                SyncManager.shared.enqueueUpsert(entry)
                SecurityEventLogger.shared.log(.entryCreated, detail: entry.name)
                savedEntryID = targetID

            case .edit(let existing):
                // Archive old password in history (already v1-encrypted; keep blob as-is)
                let oldDecrypted = (try? existing.encryptedPassword.flatMap {
                    try decryptField($0, entry: existing, field: "password", key: key)
                })
                let newPassword = nullIfEmpty(password)
                if oldDecrypted != newPassword, let oldEnc = existing.encryptedPassword {
                    let hist = PasswordHistoryEntry(entryId: existing.id, encryptedPassword: oldEnc)
                    try db.insertPasswordHistory(hist)
                }

                var updated = existing
                updated.name                = name.trimmingCharacters(in: .whitespaces)
                updated.username            = nullIfEmpty(username)
                updated.website             = nullIfEmpty(website)
                updated.encryptedPassword   = encPassword
                updated.encryptedNote       = encNote
                updated.encryptedCardNumber = encCardNumber
                updated.encryptedCardExpiry = encCardExpiry
                updated.encryptedCardCVV    = encCardCVV
                updated.entryType           = entryType
                updated.updatedAt           = Date()
                try db.updateEntry(updated)
                SyncManager.shared.enqueueUpsert(updated)
                SecurityEventLogger.shared.log(.entryUpdated, detail: updated.name)
                savedEntryID = existing.id
            }

            isSaved = true
            // Re-run audit in background so health badges stay fresh for this and
            // any other entry that may share the same password.
            PasswordHealthViewModel.runInBackground()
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

    func copyPassword() {
        copyToClipboard(password)
        SecurityEventLogger.shared.log(.passwordCopied, detail: name)
    }
    func copyUsername()  { copyToClipboard(username) }
    func copyWebsite()   { copyToClipboard(website) }
    func copyCardNumber(){ copyToClipboard(cardNumber) }

    // MARK: - Audit

    private func loadAuditRecord(entryId: UUID) {
        auditRecord = DatabaseManager.shared.fetchAuditRecord(for: entryId)
    }

    // MARK: - Password History

    private func loadPasswordHistory(entryId: UUID) {
        guard let key = MasterPasswordManager.shared.key,
              let vaultID = db.vaultID else { return }
        let rawHistory = (try? db.fetchPasswordHistory(for: entryId)) ?? []
        passwordHistory = rawHistory.compactMap { h in
            let aad = CryptoManager.aad(vaultID: vaultID, entryID: entryId, fieldName: "password")
            let plain = try? CryptoManager.decrypt(h.encryptedPassword, key: key, aad: aad)
            return plain.map { (date: h.changedAt, password: $0) }
        }
    }

    // MARK: - Crypto helpers

    private func decryptField(_ blob: String, entry: Entry, field: String, key: SymmetricKey) throws -> String {
        guard let vaultID = db.vaultID else { throw CryptoError.decryptionFailed }
        return try CryptoManager.decrypt(blob, key: key,
            aad: CryptoManager.aad(vaultID: vaultID, entryID: entry.id, fieldName: field))
    }

    /// Encrypts a field with AAD. Returns nil if text is empty.
    private func encryptFieldIfNotEmpty(_ text: String, entryID: UUID, vaultID: UUID,
                                        field: String, key: SymmetricKey) throws -> String? {
        guard !text.isEmpty else { return nil }
        return try CryptoManager.encrypt(text, key: key,
            aad: CryptoManager.aad(vaultID: vaultID, entryID: entryID, fieldName: field))
    }

    private func nullIfEmpty(_ text: String) -> String? {
        text.trimmingCharacters(in: .whitespaces).isEmpty ? nil : text.trimmingCharacters(in: .whitespaces)
    }
}
