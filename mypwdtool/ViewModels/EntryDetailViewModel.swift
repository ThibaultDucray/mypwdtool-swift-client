import Foundation
import Combine
import CryptoKit
import SwiftUI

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
    @Published var websites: [String] = [""]       // at least one row, can be empty string
    @Published var password: String = ""
    @Published var note: String = ""
    @Published var entryType: EntryType = .login

    // Card fields
    @Published var cardNumber: String = ""
    @Published var cardExpiry: String = ""
    @Published var cardCVV: String = ""
    @Published var cardPin: String = ""

    // Passkey fields
    @Published var passkeyRelyingPartyId: String = ""   // e.g. "github.com"
    @Published var passkeyCredentialId: String = ""     // base64url, plaintext in memory only
    @Published var passkeyUserHandle: String = ""       // base64url, plaintext in memory only

    // TOTP fields
    @Published var totpSecret: String = ""          // base32, plaintext in memory only
    @Published var totpCode: String = ""            // current 6-digit code
    @Published var totpSecondsRemaining: Int = 30
    @Published var totpProgress: Double = 0        // 0→1 fraction elapsed in window

    // UI State
    @Published var showPassword: Bool = false
    @Published var showCVV: Bool = false
    @Published var showCardPin: Bool = false
    @Published var generatedPassword: String = ""
    @Published var errorMessage: String?
    @Published var isSaved: Bool = false
    @Published var savedEntryID: UUID?
    @Published var isFavorite: Bool = false
    @Published var isDeleted: Bool = false
    var deletedEntryID: UUID?

    /// True while `populateFields` is being called to reflect a change made by *another*
    /// process (see the `.databaseDidOpen` observer in `init()`), not something the user typed.
    /// EntryDetailView's dirty-tracking checks this before calling `markDirty()`, since its
    /// `.onChange` handlers otherwise can't tell the two apart.
    private(set) var isApplyingExternalRefresh = false

    // Changelog
    @Published var createdAt: Date?
    @Published var updatedAt: Date?
    /// Non-nil means this entry is in the Bin (see EntryTypeFilter.bin). Drives EntryDetailView's
    /// Restore/Delete Permanently chrome in place of the normal edit form's Delete button.
    @Published var deletedAt: Date?

    // History (decrypted for display)
    @Published var passwordHistory: [(date: Date, password: String)] = []

    // Duplicates
    @Published var similarEntries: [Entry] = []

    // Audit
    @Published var auditRecord: AuditRecord? = nil

    // HIBP
    @Published var isCheckingBreach: Bool = false
    @Published var breachCheckError: String? = nil

    private let mode: Mode
    private let db = DatabaseManager.shared
    private var originalEntry: Entry?
    private var totpTimer: AnyCancellable?
    private var cancellables = Set<AnyCancellable>()

    var isNewEntry: Bool {
        if case .create = mode { return true }
        return false
    }

    var entryID: UUID? {
        if case .edit(let entry) = mode { return entry.id }
        return nil
    }

    // MARK: - Init

    init(mode: Mode) {
        self.mode = mode
        if case .edit(let entry) = mode {
            originalEntry = entry
            populateFields(from: entry)

            // Picks up changes made to this exact entry by another process while it's open here
            // — currently the Safari extension's password-creation/update path, which writes
            // straight to the shared vault file with no way to tell this in-memory view model
            // directly. `.databaseDidOpen` fires when `VaultAccessCoordinator` reopens the vault
            // after releasing it for such a write. Gated on the DB's `updated_at` actually being
            // newer than what's loaded, so this is a no-op whenever nothing external changed —
            // in particular it won't clobber in-progress local edits just because some other
            // entry happened to trigger a reopen.
            NotificationCenter.default.publisher(for: .databaseDidOpen)
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in
                    guard let self, case .edit(let original) = self.mode else { return }
                    guard let fresh = try? self.db.fetchAllEntries().first(where: { $0.id == original.id }),
                          let loadedAt = self.updatedAt, fresh.updatedAt > loadedAt
                    else { return }
                    // Without this, EntryDetailView's dirty-tracking (which watches every field
                    // via .onChange with no way to tell "the view model refreshed itself" apart
                    // from "the user typed something") sees these fields change and incorrectly
                    // prompts to discard "unsaved changes" — for a write that's already saved,
                    // just not by this process. See markDirty() in EntryDetailView.swift.
                    self.isApplyingExternalRefresh = true
                    self.populateFields(from: fresh)
                    // SwiftUI's .onChange fires on the next render pass, not synchronously in
                    // these setters — reset on the next run loop tick instead of immediately, so
                    // the flag is still true when EntryDetailView's onChange handlers actually run.
                    DispatchQueue.main.async { self.isApplyingExternalRefresh = false }
                }
                .store(in: &cancellables)
        }
    }

    // MARK: - Populate from existing entry

    private func populateFields(from entry: Entry) {
        guard let key = MasterPasswordManager.shared.key else { return }
        name      = entry.name
        username  = entry.username ?? ""
        websites  = entry.websites.isEmpty ? [""] : entry.websites
        entryType = entry.entryType

        password         = (try? entry.encryptedPassword.flatMap         { try decryptField($0, entry: entry, field: "password",          key: key) }) ?? ""
        migrateLegacyPreviousPassword(entry, key: key)
        note             = (try? entry.encryptedNote.flatMap             { try decryptField($0, entry: entry, field: "note",              key: key) }) ?? ""
        cardNumber       = (try? entry.encryptedCardNumber.flatMap       { try decryptField($0, entry: entry, field: "card_number",       key: key) }) ?? ""
        cardExpiry       = (try? entry.encryptedCardExpiry.flatMap       { try decryptField($0, entry: entry, field: "card_expiry",       key: key) }) ?? ""
        cardCVV          = (try? entry.encryptedCardCVV.flatMap          { try decryptField($0, entry: entry, field: "card_cvv",          key: key) }) ?? ""
        cardPin          = (try? entry.encryptedCardPin.flatMap          { try decryptField($0, entry: entry, field: "card_pin",          key: key) }) ?? ""

        totpSecret = (try? entry.encryptedTOTPSecret.flatMap { try decryptField($0, entry: entry, field: "totp_secret", key: key) }) ?? ""

        passkeyRelyingPartyId = entry.passkeyRelyingPartyId ?? ""
        passkeyCredentialId   = (try? entry.encryptedPasskeyCredentialId.flatMap { try decryptField($0, entry: entry, field: "passkey_credential_id", key: key) }) ?? ""
        passkeyUserHandle     = (try? entry.encryptedPasskeyUserHandle.flatMap   { try decryptField($0, entry: entry, field: "passkey_user_handle",   key: key) }) ?? ""

        isFavorite = entry.isFavorite
        createdAt = entry.createdAt
        updatedAt = entry.updatedAt
        deletedAt = entry.deletedAt

        loadPasswordHistory(entryId: entry.id)
        loadAuditRecord(entryId: entry.id)
        loadSimilarEntries(for: entry)
        if !totpSecret.isEmpty { startTOTPTimer() }
    }

    /// One-time cleanup for the now-removed "Previous password" quick-change feature (2026-07-30)
    /// — `encryptedPreviousPassword` used to be a short-lived, interactive undo helper; Password
    /// History replaces its purpose more robustly (multiple entries, not just one ephemeral
    /// slot), so the whole UI around it is gone. Any entry that still carries a legacy value here
    /// (from before this removal, or from a not-yet-updated device that pre-dates the extension
    /// fix — see NativeMessageRouter.swift's own history) gets that value migrated into Password
    /// History instead of just silently discarded, then the field is cleared so this only runs
    /// once per entry.
    private func migrateLegacyPreviousPassword(_ entry: Entry, key: SymmetricKey) {
        guard let encrypted = entry.encryptedPreviousPassword,
              let decrypted = try? decryptField(encrypted, entry: entry, field: "previous_password", key: key),
              !decrypted.isEmpty,
              let vaultID = db.vaultID
        else { return }
        // password_history rows are always decrypted under field "password" (see
        // loadPasswordHistory) — re-encrypt under that AAD rather than carrying over the
        // "previous_password"-AAD ciphertext as-is, which would just recreate the exact
        // AAD-mismatch bug this whole cleanup exists to get rid of.
        guard let reEncrypted = try? CryptoManager.encrypt(decrypted, key: key,
            aad: CryptoManager.aad(vaultID: vaultID, entryID: entry.id, fieldName: "password"))
        else { return }
        let hist = PasswordHistoryEntry(entryId: entry.id, encryptedPassword: reEncrypted)
        try? db.insertPasswordHistory(hist)
        var cleared = entry
        cleared.encryptedPreviousPassword = nil
        try? db.updateEntry(cleared)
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
            let targetID: UUID
            if case .edit(let existing) = mode { targetID = existing.id } else { targetID = UUID() }

            let encPassword         = try encryptFieldIfNotEmpty(password,         entryID: targetID, vaultID: vaultID, field: "password",          key: key)
            let encNote             = try encryptFieldIfNotEmpty(note,             entryID: targetID, vaultID: vaultID, field: "note",               key: key)
            let encCardNumber       = try encryptFieldIfNotEmpty(cardNumber,       entryID: targetID, vaultID: vaultID, field: "card_number",        key: key)
            let encCardExpiry       = try encryptFieldIfNotEmpty(cardExpiry,       entryID: targetID, vaultID: vaultID, field: "card_expiry",        key: key)
            let encCardCVV          = try encryptFieldIfNotEmpty(cardCVV,          entryID: targetID, vaultID: vaultID, field: "card_cvv",           key: key)
            let encCardPin          = try encryptFieldIfNotEmpty(cardPin,          entryID: targetID, vaultID: vaultID, field: "card_pin",           key: key)
            let encTOTPSecret       = try encryptFieldIfNotEmpty(totpSecret.trimmingCharacters(in: .whitespaces),
                                                                 entryID: targetID, vaultID: vaultID, field: "totp_secret", key: key)
            let encPasskeyCredId    = try encryptFieldIfNotEmpty(passkeyCredentialId.trimmingCharacters(in: .whitespaces),
                                                                 entryID: targetID, vaultID: vaultID, field: "passkey_credential_id", key: key)
            let encPasskeyUserHandle = try encryptFieldIfNotEmpty(passkeyUserHandle.trimmingCharacters(in: .whitespaces),
                                                                  entryID: targetID, vaultID: vaultID, field: "passkey_user_handle", key: key)
            let cleanPasskeyRpId    = nullIfEmpty(passkeyRelyingPartyId)

            let cleanWebsites = websites.map { $0.trimmingCharacters(in: .whitespaces) }
                                        .filter { !$0.isEmpty }

            switch mode {
            case .create:
                let entry = Entry(
                    id: targetID,
                    name: name.trimmingCharacters(in: .whitespaces),
                    username: nullIfEmpty(username),
                    websites: cleanWebsites,
                    encryptedPassword: encPassword,
                    encryptedNote: encNote,
                    encryptedCardNumber: encCardNumber,
                    encryptedCardExpiry: encCardExpiry,
                    encryptedCardCVV: encCardCVV,
                    encryptedCardPin: encCardPin,
                    encryptedTOTPSecret:          encTOTPSecret,
                    passkeyRelyingPartyId:        cleanPasskeyRpId,
                    encryptedPasskeyCredentialId: encPasskeyCredId,
                    encryptedPasskeyUserHandle:   encPasskeyUserHandle,
                    entryType: entryType,
                    isFavorite: isFavorite
                )
                try db.insertEntry(entry)
                SyncManager.shared.enqueueUpsert(entry)
                SecurityEventLogger.shared.log(.entryCreated, detail: entry.name)
                savedEntryID = targetID

            case .edit(let existing):
                // Archive old password in history
                let oldDecrypted = (try? existing.encryptedPassword.flatMap {
                    try decryptField($0, entry: existing, field: "password", key: key)
                })
                let newPassword = nullIfEmpty(password)
                if oldDecrypted != newPassword, let oldEnc = existing.encryptedPassword {
                    let hist = PasswordHistoryEntry(entryId: existing.id, encryptedPassword: oldEnc)
                    try db.insertPasswordHistory(hist)
                }

                var updated = existing
                updated.name                        = name.trimmingCharacters(in: .whitespaces)
                updated.username                    = nullIfEmpty(username)
                updated.websites                    = cleanWebsites
                updated.encryptedPassword           = encPassword
                updated.encryptedNote               = encNote
                updated.encryptedCardNumber         = encCardNumber
                updated.encryptedCardExpiry         = encCardExpiry
                updated.encryptedCardCVV            = encCardCVV
                updated.encryptedCardPin            = encCardPin
                updated.encryptedTOTPSecret         = encTOTPSecret
                updated.passkeyRelyingPartyId       = cleanPasskeyRpId
                updated.encryptedPasskeyCredentialId = encPasskeyCredId
                updated.encryptedPasskeyUserHandle  = encPasskeyUserHandle
                updated.entryType                   = entryType
                updated.isFavorite                  = isFavorite
                updated.updatedAt                   = Date()
                try db.updateEntry(updated)
                SyncManager.shared.enqueueUpsert(updated)
                SecurityEventLogger.shared.log(.entryUpdated, detail: updated.name)
                savedEntryID = existing.id
                // save() itself just inserted a password_history row above (when the password
                // actually changed) but never refreshed the @Published passwordHistory array
                // that drives the "Password history" button's visibility — it only picked up
                // the change later via the external-refresh path (.databaseDidOpen), which
                // needed navigating away and back to re-trigger. Observed live (2026-07-29).
                loadPasswordHistory(entryId: existing.id)
            }

            isSaved = true
            PasswordHealthViewModel.runInBackground()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Website helpers

    func addWebsite()                    { websites.append("") }
    func removeWebsite(at index: Int)    { guard websites.count > 1 else { return }; websites.remove(at: index) }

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
        ClipboardClearGuard.shared.scheduleClear(for: text)
    }

    func copyPassword()  { copyToClipboard(password);  SecurityEventLogger.shared.log(.passwordCopied, detail: name) }
    func copyUsername()  { copyToClipboard(username) }
    func copyWebsite()   { if let w = websites.first(where: { !$0.isEmpty }) { copyToClipboard(w) } }
    func copyCardNumber() {
        copyToClipboard(cardNumber)
        SecurityEventLogger.shared.log(.cardNumberCopied, detail: name)
    }

    func revealCVV() {
        showCVV = true
        SecurityEventLogger.shared.log(.passwordRevealed, detail: "\(name) (CVV)")
    }

    func revealCardPin() {
        showCardPin = true
        SecurityEventLogger.shared.log(.passwordRevealed, detail: "\(name) (PIN)")
    }

    // MARK: - Favorite

    func toggleFavorite() {
        guard let id = entryID else { return }
        isFavorite.toggle()
        try? db.setFavorite(isFavorite, forEntry: id)
        if let updated = db.fetchEntry(id: id) {
            SyncManager.shared.enqueueUpsert(updated)
        }
        SecurityEventLogger.shared.log(.entryFavorited,
            detail: isFavorite ? name : "\(name) (removed)")
        // Notify the list so it reloads the stale cached entry
        savedEntryID = id
        isSaved = true
    }

    // MARK: - Delete / Bin

    /// Moves the entry to the Bin (soft delete) — reversible via `restoreEntry()`, and
    /// automatically purged 30 days later (see BinPurger). Syncs like any other field edit via
    /// upsert, so every device sees the same Bin state, not just this one.
    func deleteEntry() {
        guard let id = entryID, let existing = try? db.fetchAllEntries().first(where: { $0.id == id })
        else { return }
        var updated = existing
        updated.deletedAt = Date()
        updated.updatedAt = Date()
        try? db.updateEntry(updated)
        // Matches EntryListViewModel.deleteEntry — without this, an entry binned from here (as
        // opposed to the list's swipe action) keeps its stale duplicate_pairs rows, and can keep
        // showing up in a "duplicate" group's badge/list even though it's now in the Bin.
        try? db.removeDuplicatePairs(for: id)
        SyncManager.shared.enqueueUpsert(updated)
        SecurityEventLogger.shared.log(.entryTrashed, detail: name)
        deletedEntryID = id
        isDeleted = true
        PasswordHealthViewModel.runInBackground()
    }

    /// Clears the Bin marker, putting the entry back among normal entries everywhere it was
    /// filtered out of. Stays on the same detail view (unlike deleteEntry/permanentlyDeleteEntry,
    /// which both close it) — nothing else to navigate away from.
    func restoreEntry() {
        guard let id = entryID, let existing = try? db.fetchAllEntries().first(where: { $0.id == id })
        else { return }
        var updated = existing
        updated.deletedAt = nil
        updated.updatedAt = Date()
        try? db.updateEntry(updated)
        SyncManager.shared.enqueueUpsert(updated)
        SecurityEventLogger.shared.log(.entryRestored, detail: name)
        deletedAt = nil
        savedEntryID = id
        isSaved = true
    }

    /// The real, irreversible removal — either the user emptying an entry out of the Bin, or
    /// the 30-day auto-purge (BinPurger, which calls the equivalent logic directly against the
    /// DB rather than through a view model instance).
    func permanentlyDeleteEntry() {
        guard let id = entryID else { return }
        try? db.deleteEntry(id: id)
        try? db.removeDuplicatePairs(for: id)
        SyncManager.shared.enqueueDelete(entryId: id)
        SecurityEventLogger.shared.log(.entryDeleted, detail: name)
        deletedEntryID = id
        isDeleted = true
        PasswordHealthViewModel.runInBackground()
    }

    // MARK: - TOTP

    func startTOTPTimer() {
        refreshTOTPCode()
        totpTimer = Timer.publish(every: 1, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.refreshTOTPCode() }
    }

    func stopTOTPTimer() {
        totpTimer = nil
        totpCode = ""
    }

    private func refreshTOTPCode() {
        let secret = totpSecret.trimmingCharacters(in: .whitespaces)
        guard !secret.isEmpty else { stopTOTPTimer(); return }
        totpCode             = TOTPGenerator.generate(base32Secret: secret) ?? "------"
        totpSecondsRemaining = TOTPGenerator.secondsRemaining()
        totpProgress         = TOTPGenerator.progress()
    }

    func copyTOTPCode() {
        guard !totpCode.isEmpty else { return }
        copyToClipboard(totpCode)
    }

    // MARK: - Similar entries

    private func loadSimilarEntries(for entry: Entry) {
        let all = (try? db.fetchAllEntries()) ?? []
        similarEntries = DuplicateDetector.similarEntries(to: entry, in: all)
    }

    // MARK: - Audit

    private func loadAuditRecord(entryId: UUID) {
        auditRecord = DatabaseManager.shared.fetchAuditRecord(for: entryId)
    }

    // MARK: - HIBP Breach Check

    /// Called when the user edits the password field. Clears any stale HIBP result
    /// so the "Check" button reappears and the old result isn't shown for a new password.
    func passwordFieldChanged() {
        guard auditRecord?.hibpCheckedAt != nil else { return }
        auditRecord?.hibpBreachCount = nil
        auditRecord?.hibpCheckedAt   = nil
    }

    func checkBreach() {
        guard !password.isEmpty, !isCheckingBreach else { return }
        isCheckingBreach = true
        breachCheckError = nil
        let pwd = password
        let entryId: UUID? = {
            if case .edit(let e) = mode { return e.id }
            return nil
        }()
        Task {
            do {
                let count = try await HIBPService.checkPassword(pwd)
                if var record = auditRecord {
                    record.hibpBreachCount = count
                    record.hibpCheckedAt   = Date()
                    auditRecord = record
                } else if let id = entryId {
                    // No audit row yet — store a minimal one
                    DatabaseManager.shared.saveHIBPResult(for: id, breachCount: count)
                    auditRecord = DatabaseManager.shared.fetchAuditRecord(for: id)
                }
                if let id = entryId {
                    DatabaseManager.shared.saveHIBPResult(for: id, breachCount: count)
                }
                if count > 0 {
                    SecurityEventLogger.shared.log(.breachedPasswordFound,
                                                   detail: "\(count) breach(es)")
                }
            } catch {
                breachCheckError = error.localizedDescription
            }
            isCheckingBreach = false
        }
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
        guard let vaultID = db.vaultID else {
            print("[DecryptField] vaultID nil for field=\(field) entry=\(entry.id)")
            throw CryptoError.decryptionFailed
        }
        do {
            let result = try CryptoManager.decrypt(blob, key: key,
                aad: CryptoManager.aad(vaultID: vaultID, entryID: entry.id, fieldName: field))
            if field == "password" { print("[DecryptField] OK vaultID=\(vaultID) entryID=\(entry.id)") }
            return result
        } catch {
            if field == "password" { print("[DecryptField] FAILED vaultID=\(vaultID) entryID=\(entry.id) error=\(error)") }
            throw error
        }
    }

    private func encryptFieldIfNotEmpty(_ text: String, entryID: UUID, vaultID: UUID,
                                        field: String, key: SymmetricKey) throws -> String? {
        guard !text.isEmpty else { return nil }
        return try CryptoManager.encrypt(text, key: key,
            aad: CryptoManager.aad(vaultID: vaultID, entryID: entryID, fieldName: field))
    }

    private func nullIfEmpty(_ text: String) -> String? {
        text.trimmingCharacters(in: .whitespaces).isEmpty ? nil : text.trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Memory hygiene

    /// Clears decrypted plaintext held only for display/editing. Called on view disappearance
    /// and on deinit, so a dismissed/deallocated detail view doesn't keep this entry's secrets
    /// resident in memory for the rest of the unlocked session.
    func clearSensitiveFields() {
        password = ""
        note = ""
        cardNumber = ""
        cardExpiry = ""
        cardCVV = ""
        cardPin = ""
        passkeyCredentialId = ""
        passkeyUserHandle = ""
        totpSecret = ""
        totpCode = ""
        generatedPassword = ""
        passwordHistory = []
    }
}
