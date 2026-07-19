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
class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {

    func beginRequest(with context: NSExtensionContext) {
        let request = context.inputItems.first as? NSExtensionItem
        let message = Self.extractMessage(from: request) as? [String: Any] ?? [:]

        os_log(.default, "Received message from browser.runtime.sendNativeMessage: %@",
               String(describing: message))

        Task { @MainActor in
            let responseDict = Self.handle(message)
            let response = NSExtensionItem()
            if #available(iOS 15.0, macOS 11.0, *) {
                response.userInfo = [SFExtensionMessageKey: responseDict]
            } else {
                response.userInfo = ["message": responseDict]
            }
            context.completeRequest(returningItems: [response], completionHandler: nil)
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
            return ["locked": true]
        }
        return ["matches": matchingEntries(domain: domain)]
    }

    // MARK: - unlock

    @MainActor
    private static func handleUnlock(password: String, domain: String) -> [String: Any] {
        ensureVaultOpen()
        guard !password.isEmpty else { return ["error": "wrong_password"] }
        do {
            let ok = try MasterPasswordManager.shared.unlock(password: password)
            guard ok else { return ["error": "wrong_password"] }
        } catch {
            return ["error": "wrong_password"]
        }
        return ["matches": matchingEntries(domain: domain)]
    }

    // MARK: - getCredential

    @MainActor
    private static func handleGetCredential(idString: String) -> [String: Any] {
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
        let username = (entry.username?.isEmpty == false) ? entry.username! : entry.name
        return ["username": username, "password": password]
    }

    // MARK: - Helpers

    @MainActor
    private static func ensureVaultOpen() {
        guard !DatabaseManager.shared.isOpen else { return }
        DatabaseManager.shared.openSavedVault(readOnly: true)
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
