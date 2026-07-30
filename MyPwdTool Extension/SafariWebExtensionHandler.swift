//
//  SafariWebExtensionHandler.swift
//  My Pwd Tool Extension
//
//  Created by Thibault DUCRAY on 28/04/2026.
//

import SafariServices
import CryptoKit
import os.log

/// Native message handler for the Safari web extension. Talks to `popup.js` via
/// `background.js`'s `browser.runtime.sendNativeMessage` relay (see Resources/background.js).
///
/// Protocol (message → response), matching what Resources/popup.js sends:
///   {action: "getMatches", domain}       → {locked: true} | {matches: [{id, name, username}]}
///   {action: "unlock", password, domain} → {error: "wrong_password"} | {matches: [...]}
///   {action: "getCredential", id}        → {username, password} | {error: "locked"|"not_found"}
///
/// And from Resources/background.js's password-capture flow (see its own header comment):
///   {action: "checkSaveCandidate", domain, username, password} → {kind: "create"|"update"|"locked"|"none", entryId?}
///   {action: "savePassword", domain, username, password, kind, entryId?} → {success: true} | {error}
///   {action: "getLockState"} → {locked: Bool} — polled by background.js to badge the toolbar icon
///
/// Opens the vault directly from the shared App Group container (see VaultStorage.swift) —
/// the same file the main app and AutoFillProvider/AutoFillProviderMac use, not a separate
/// copy — via `DatabaseManager.openSavedVault(readOnly:)`. No new IPC/bridge needed, this
/// target already has the App Group entitlement.
/// NSExtensionContext isn't Sendable, but it's safe to hand across the Task boundary here:
/// we only call `completeRequest` on it, once, after hopping to the main actor.
private struct UncheckedSendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {

    func beginRequest(with context: NSExtensionContext) {
        let request = context.inputItems.first as? NSExtensionItem
        let message = Self.extractMessage(from: request) as? [String: Any] ?? [:]

        os_log(.default, "Received message from browser.runtime.sendNativeMessage: %@",
               String(describing: message))

        let box = UncheckedSendableBox(context)
        Task { @MainActor in
            let responseDict = await Self.handle(message)
            let response = NSExtensionItem()
            if #available(iOS 15.0, macOS 11.0, *) {
                response.userInfo = [SFExtensionMessageKey: responseDict]
            } else {
                response.userInfo = ["message": responseDict]
            }
            box.value.completeRequest(returningItems: [response], completionHandler: nil)
        }
    }

    private static func extractMessage(from request: NSExtensionItem?) -> Any? {
        if #available(iOS 15.0, macOS 11.0, *) {
            return request?.userInfo?[SFExtensionMessageKey]
        } else {
            return request?.userInfo?["message"]
        }
    }

    // MARK: - Action routing

    @MainActor
    private static func handle(_ message: [String: Any]) async -> [String: Any] {
        guard let action = message["action"] as? String else {
            return ["error": "missing_action"]
        }
        switch action {
        case "getMatches":
            return handleGetMatches(domain: message["domain"] as? String ?? "")
        case "unlock":
            return handleUnlock(password: message["password"] as? String ?? "",
                                 domain: message["domain"] as? String ?? "")
        case "getCredential":
            return handleGetCredential(idString: message["id"] as? String ?? "")
        case "checkSaveCandidate":
            return handleCheckSaveCandidate(domain: message["domain"] as? String ?? "",
                                             username: message["username"] as? String ?? "",
                                             password: message["password"] as? String ?? "")
        case "savePassword":
            return await handleSavePassword(domain: message["domain"] as? String ?? "",
                                             username: message["username"] as? String ?? "",
                                             password: message["password"] as? String ?? "",
                                             kind: message["kind"] as? String ?? "",
                                             entryIdString: message["entryId"] as? String)
        case "getLockState":
            // Cheap, deliberately doesn't touch entries at all — background.js polls this
            // periodically (via the alarms API, since MV3 service workers can't rely on
            // setInterval surviving suspension) to badge the toolbar icon when locked.
            ensureVaultOpen()
            return ["locked": !MasterPasswordManager.shared.isUnlocked]
        default:
            return ["error": "unknown_action"]
        }
    }

    // MARK: - getMatches

    @MainActor
    private static func handleGetMatches(domain: String) -> [String: Any] {
        ensureVaultOpen()
        guard MasterPasswordManager.shared.isUnlocked else {
            return ["locked": true, "vaultName": vaultName as Any]
        }
        return ["matches": matchingEntries(domain: domain), "vaultName": vaultName as Any]
    }

    // MARK: - unlock

    @MainActor
    private static func handleUnlock(password: String, domain: String) -> [String: Any] {
        ensureVaultOpen()
        guard !password.isEmpty else { return ["error": "wrong_password"] }
        do {
            let ok = try MasterPasswordManager.shared.unlock(password: password)
            guard ok else { return ["error": "wrong_password"] }
            unlockedVaultID = DatabaseManager.shared.vaultID
        } catch {
            return ["error": "wrong_password"]
        }
        return ["matches": matchingEntries(domain: domain), "vaultName": vaultName as Any]
    }

    /// Mirrors the active vault's name — see `VaultRegistry.mirrorActiveVaultToAppGroup()` for
    /// why this can't just be read from `VaultRegistry` directly in this process. Shown in the
    /// popup so it's clear which vault (and therefore which master password) is being unlocked,
    /// since different vaults can have different master passwords.
    private static var vaultName: String? {
        AppGroup.defaults.string(forKey: "active_vault_name")
    }

    // MARK: - getCredential

    @MainActor
    private static func handleGetCredential(idString: String) -> [String: Any] {
        ensureVaultOpen()
        guard MasterPasswordManager.shared.isUnlocked, let key = MasterPasswordManager.shared.key else {
            return ["error": "locked"]
        }
        guard let entryID = UUID(uuidString: idString),
              let entries = try? DatabaseManager.shared.fetchActiveEntries(),
              let entry = entries.first(where: { $0.id == entryID })
        else {
            return ["error": "not_found"]
        }
        guard let encPwd = entry.encryptedPassword,
              let password = decryptPassword(encPwd, entry: entry, key: key)
        else {
            return ["error": "not_found"]
        }
        SecurityEventLogger.shared.log(.passwordRevealed, detail: entry.name)
        // Unlike AutoFillProviderMac's fallback-to-entry-name (needed there because
        // ASPasswordCredential requires a non-empty "user" display string), this value gets
        // typed directly into a real HTML username field by content.js — falling back to the
        // entry's name would incorrectly fill the page's username field with e.g. "GitHub"
        // when the entry genuinely has no saved username. Leave it empty in that case.
        return ["username": entry.username ?? "", "password": password]
    }

    // MARK: - checkSaveCandidate / savePassword (password creation/update from a captured form)

    /// Whether a just-submitted (domain, username, password) is worth offering to save, and as
    /// what: a brand-new entry, an update to an existing one, "locked" (can't tell which without
    /// decrypting, but still worth surfacing — the banner shows a locked state rather than
    /// silently saying nothing happened), or "none" (already saved identically, or genuinely
    /// ambiguous). A passive background check must never itself prompt for the master password,
    /// so "locked" is as far as this can go without the user acting first.
    @MainActor
    private static func handleCheckSaveCandidate(domain: String, username: String, password: String) -> [String: Any] {
        ensureVaultOpen()
        guard MasterPasswordManager.shared.isUnlocked, let key = MasterPasswordManager.shared.key,
              let vaultID = DatabaseManager.shared.vaultID
        else {
            return ["kind": "locked"]
        }
        let candidates = entriesMatching(domain: domain)
        // Prefer a same-username match; with no username on the form (or no match) but exactly
        // one existing entry for this domain, that's still an unambiguous update candidate —
        // beyond that it's genuinely ambiguous (which of several accounts changed?) and this
        // passive flow shouldn't guess.
        let usernameMatch = candidates.first { ($0.username ?? "").caseInsensitiveCompare(username) == .orderedSame }
        guard let existing = usernameMatch ?? (candidates.count == 1 ? candidates[0] : nil) else {
            return candidates.isEmpty ? ["kind": "create"] : ["kind": "none"]
        }
        if let encPwd = existing.encryptedPassword,
           let decrypted = try? CryptoManager.decrypt(encPwd, key: key,
               aad: CryptoManager.aad(vaultID: vaultID, entryID: existing.id, fieldName: "password")),
           decrypted == password {
            return ["kind": "none"] // identical to what's already stored
        }
        return ["kind": "update", "entryId": existing.id.uuidString]
    }

    /// Writes the new/updated entry. Coordinates with the main app via `VaultAccessCoordinator`
    /// so a live main-app process briefly releases the vault instead of both processes holding
    /// a write connection at once — see VaultAccessCoordinator.swift. `defer` guarantees the
    /// vault is closed and the main app told it can reopen even if the write throws partway.
    ///
    /// `SyncManager` isn't linked into this target, so this can't enqueue the change for sync
    /// itself — it marks the entry in `pending_sync_entries` instead (see
    /// `DatabaseManager.markPendingSync`), which the main app drains and hands to `SyncManager`
    /// the next time it opens the vault (covers both an ordinary launch and the moment it
    /// reopens after `notifyWriteComplete()` below).
    @MainActor
    private static func handleSavePassword(
        domain: String, username: String, password: String, kind: String, entryIdString: String?
    ) async -> [String: Any] {
        guard MasterPasswordManager.shared.isUnlocked, let key = MasterPasswordManager.shared.key else {
            return ["error": "locked"]
        }
        await VaultAccessCoordinator.requestExclusiveAccess()
        defer { VaultAccessCoordinator.notifyWriteComplete() }

        DatabaseManager.shared.close()
        guard DatabaseManager.shared.openSavedVault(readOnly: false),
              let vaultID = DatabaseManager.shared.vaultID
        else {
            return ["error": "open_failed"]
        }
        defer { DatabaseManager.shared.close() }

        do {
            if kind == "update",
               let idString = entryIdString, let entryID = UUID(uuidString: idString),
               let entries = try? DatabaseManager.shared.fetchActiveEntries(),
               var entry = entries.first(where: { $0.id == entryID }) {
                // Same fix as NativeMessageRouter.swift's handleSavePassword — see its comment
                // for the full explanation (archives into Password History instead of the
                // ephemeral encryptedPreviousPassword slot, which was both a UX bug — a synced
                // password change showed up as a spurious "Previous" row instead of a normal
                // Password History entry — and a correctness bug, since AAD is field-name-bound).
                if let oldEncrypted = entry.encryptedPassword {
                    let hist = PasswordHistoryEntry(entryId: entry.id, encryptedPassword: oldEncrypted)
                    try? DatabaseManager.shared.insertPasswordHistory(hist)
                }
                entry.encryptedPassword = try CryptoManager.encrypt(password, key: key,
                    aad: CryptoManager.aad(vaultID: vaultID, entryID: entry.id, fieldName: "password"))
                entry.updatedAt = Date()
                try DatabaseManager.shared.updateEntry(entry)
                DatabaseManager.shared.markPendingSync(entryID: entry.id, updatedAt: entry.updatedAt)
                SecurityEventLogger.shared.log(.entryUpdated, detail: entry.name)
            } else {
                let entryID = UUID()
                let encryptedPassword = try CryptoManager.encrypt(password, key: key,
                    aad: CryptoManager.aad(vaultID: vaultID, entryID: entryID, fieldName: "password"))
                let entry = Entry(
                    id: entryID,
                    name: extractDomain(domain) ?? domain,
                    username: username.isEmpty ? nil : username,
                    websites: [domain],
                    encryptedPassword: encryptedPassword
                )
                try DatabaseManager.shared.insertEntry(entry)
                DatabaseManager.shared.markPendingSync(entryID: entry.id, updatedAt: entry.updatedAt)
                SecurityEventLogger.shared.log(.entryCreated, detail: entry.name)
            }
        } catch {
            return ["error": "write_failed"]
        }
        return ["success": true]
    }

    /// Entries whose stored website(s) share a registrable domain with the given one. Shared by
    /// `matchingEntries` (fill) and `handleCheckSaveCandidate` (save/update); the former trims
    /// the result down to the small dictionary shape the popup needs.
    @MainActor
    private static func entriesMatching(domain: String) -> [Entry] {
        guard !domain.isEmpty, let entries = try? DatabaseManager.shared.fetchActiveEntries() else {
            return []
        }
        let targetDomain = extractDomain(domain) ?? domain.lowercased()
        return entries.filter { entry in
            entry.websites.contains { extractDomain($0) == targetDomain }
        }
    }

    // MARK: - Helpers

    /// The vault ID that `MasterPasswordManager.shared`'s currently-cached DEK belongs to.
    /// `MasterPasswordManager` has no notion of "which vault" itself — its key is process-global
    /// — so if the active vault now points at a different file than the one this key was
    /// unlocked for, that key is stale and must not be reused (see `ensureVaultOpen` below).
    private static var unlockedVaultID: UUID?

    /// Always reopens rather than reusing an already-open connection: this extension's native
    /// handler process is kept alive by Safari across many popup invocations, and the active
    /// vault (which file `resolvedActiveVaultURL` points at) can change between requests if the
    /// user switches vaults in the main app. Reopening each time is cheap (small local SQLite
    /// file, read-only) and guarantees the right file is open.
    ///
    /// Also guards against a stale unlock: if the reopened vault's ID differs from the one
    /// `MasterPasswordManager`'s cached key belongs to (i.e. the user switched active vaults in
    /// the main app since this process last unlocked), force a re-lock so the popup prompts for
    /// that vault's own master password instead of silently reusing the wrong DEK.
    @MainActor
    private static func ensureVaultOpen() {
        if DatabaseManager.shared.isOpen {
            DatabaseManager.shared.close()
        }
        DatabaseManager.shared.openSavedVault(readOnly: true)

        // Only force a re-lock on a *confirmed* different vault ID, never merely "couldn't read
        // one this time" (`currentID == nil`). Reading `vaultID` here can race the main app's own
        // close()+reopen of the very same file at launch — a concurrent read landing mid-write
        // (e.g. SQLITE_BUSY) silently returns nil, not an error, from `vaultID`'s getter. Treating
        // that transient nil as "a different vault" was spuriously locking the extension every
        // time the main app happened to start around the same moment.
        if MasterPasswordManager.shared.isUnlocked,
           let currentID = DatabaseManager.shared.vaultID,
           currentID != unlockedVaultID {
            MasterPasswordManager.shared.lock()
        }
    }

    /// Entries whose stored website(s) share a registrable domain with the page's domain,
    /// trimmed to what the popup needs to render the match list.
    @MainActor
    private static func matchingEntries(domain: String) -> [[String: Any]] {
        entriesMatching(domain: domain).map { entry in
            [
                "id": entry.id.uuidString,
                "name": entry.name,
                "username": entry.username ?? "",
            ]
        }
    }

    /// Extracts a normalized registrable-ish domain ("login.github.com" → "github.com") from a
    /// URL or bare hostname string. Deliberately duplicated from Services/DuplicateDetector.swift
    /// rather than depending on it — that file isn't part of this extension target's shared-file
    /// set, and this normalization is tiny/stable enough not to warrant changing target membership.
    private static func extractDomain(_ url: String) -> String? {
        var s = url.lowercased().trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return nil }
        if let r = s.range(of: "://") { s = String(s[r.upperBound...]) }
        if let at = s.firstIndex(of: "@") { s = String(s[s.index(after: at)...]) }
        for ch: Character in ["/", "?", "#"] {
            if let idx = s.firstIndex(of: ch) { s = String(s[..<idx]) }
        }
        if let colon = s.lastIndex(of: ":"),
           s[s.index(after: colon)...].allSatisfy(\.isNumber) {
            s = String(s[..<colon])
        }
        if s.hasPrefix("www.") { s = String(s.dropFirst(4)) }
        guard s.contains("."), !s.isEmpty, !s.hasPrefix("."), !s.hasSuffix(".") else { return nil }
        // Keep last two components (strip subdomains) — was missing from this deliberately-
        // duplicated copy of DuplicateDetector.extractDomain, causing a real bug: a
        // password-change page on a different subdomain than where an entry was originally
        // saved (e.g. "account.example.com" vs "login.example.com") never matched it, so
        // save/update detection always fell through to "create a new entry" instead.
        let parts = s.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        return parts.suffix(2).joined(separator: ".")
    }

    @MainActor
    private static func decryptPassword(_ blob: String, entry: Entry, key: SymmetricKey) -> String? {
        guard let vaultID = DatabaseManager.shared.vaultID else { return nil }
        return try? CryptoManager.decrypt(blob, key: key,
            aad: CryptoManager.aad(vaultID: vaultID, entryID: entry.id, fieldName: "password"))
    }

}
