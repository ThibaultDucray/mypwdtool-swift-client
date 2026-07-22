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
/// Reuses the same App Group vault-snapshot mechanism as AutoFillProvider/AutoFillProviderMac
/// (DatabaseManager.openSavedVault(readOnly:) falls back to the App Group copy written by the
/// main app when the app's own Application Support directory isn't reachable from an extension
/// process) — no new IPC/bridge needed, this target already has the App Group entitlement.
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
            let responseDict = Self.handle(message)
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
    private static func handle(_ message: [String: Any]) -> [String: Any] {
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

    /// Mirrors VaultRegistry's name for the vault currently reflected in the App Group
    /// snapshot — see the comment in DatabaseManager.copyVaultToAppGroup() for why this can't
    /// just be read from VaultRegistry directly in this process. Shown in the popup so it's
    /// clear which vault (and therefore which master password) is being unlocked, since
    /// different vaults can have different master passwords.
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
              let entries = try? DatabaseManager.shared.fetchAllEntries(),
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

    // MARK: - Helpers

    /// The vault ID that `MasterPasswordManager.shared`'s currently-cached DEK belongs to.
    /// `MasterPasswordManager` has no notion of "which vault" itself — its key is process-global
    /// — so if the App Group snapshot now points at a different vault than the one this key was
    /// unlocked for, that key is stale and must not be reused (see `ensureVaultOpen` below).
    private static var unlockedVaultID: UUID?

    /// Always reopens against the current App Group snapshot rather than reusing an
    /// already-open connection: this extension's native-handler process is kept alive by
    /// Safari across many popup invocations, but the main app replaces the snapshot file
    /// via remove+copy (not an atomic rename) every time the vault changes. A connection
    /// opened before that swap ends up pinned to the now-unlinked file, so every read after
    /// the first would silently return nothing. Reopening each time is cheap (small local
    /// SQLite file, read-only) and avoids that staleness entirely.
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

        if MasterPasswordManager.shared.isUnlocked, DatabaseManager.shared.vaultID != unlockedVaultID {
            MasterPasswordManager.shared.lock()
        }
    }

    /// Entries whose stored website(s) share a registrable domain with the page's domain.
    @MainActor
    private static func matchingEntries(domain: String) -> [[String: Any]] {
        guard !domain.isEmpty, let entries = try? DatabaseManager.shared.fetchAllEntries() else {
            return []
        }
        let targetDomain = extractDomain(domain) ?? domain.lowercased()
        return entries
            .filter { entry in
                entry.websites.contains { website in
                    extractDomain(website) == targetDomain
                }
            }
            .map { entry in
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
        return s
    }

    private static func decryptPassword(_ blob: String, entry: Entry, key: SymmetricKey) -> String? {
        guard let vaultID = DatabaseManager.shared.vaultID else { return nil }
        return try? CryptoManager.decrypt(blob, key: key,
            aad: CryptoManager.aad(vaultID: vaultID, entryID: entry.id, fieldName: "password"))
    }

}
