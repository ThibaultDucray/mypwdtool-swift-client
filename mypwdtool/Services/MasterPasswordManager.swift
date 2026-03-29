import Foundation
import CryptoKit
import Combine
import AuthenticationServices
import LocalAuthentication

// MARK: - MasterPasswordManager

/// Holds the derived AES key in memory. Never persists the master password or key.
final class MasterPasswordManager: ObservableObject {

    static let shared = MasterPasswordManager()

    @Published private(set) var isUnlocked: Bool = false
    @Published private(set) var expiryHours: Int = AppSettings.defaultExpiryHours

    private var symmetricKey: SymmetricKey?
    private var unlockTime: Date?
    private var expiryTimer: Timer?

    private init() {
        loadExpiryHours()
    }

    // MARK: - Public API

    var key: SymmetricKey? { symmetricKey }

    /// Sets up the app for first launch: generates salt, derives key, stores verification token.
    func setupMasterPassword(_ password: String) throws {
        let salt = CryptoManager.generateSalt()
        let key  = try CryptoManager.deriveKey(from: password, salt: salt)
        let token = try CryptoManager.createVerificationToken(key: key)

        let db = DatabaseManager.shared
        db.setSetting("pbkdf2_salt", value: salt.base64EncodedString())
        db.setSetting("verification_token", value: token)

        unlock(key: key)
    }

    /// Attempts to unlock with the provided password. Returns true on success.
    @discardableResult
    func unlock(password: String) throws -> Bool {
        guard
            let saltB64  = DatabaseManager.shared.getSetting("pbkdf2_salt"),
            let salt     = Data(base64Encoded: saltB64),
            let token    = DatabaseManager.shared.getSetting("verification_token")
        else { return false }

        let key = try CryptoManager.deriveKey(from: password, salt: salt)
        guard CryptoManager.verifyMasterPassword(token: token, key: key) else { return false }

        unlock(key: key)
        return true
    }

    /// Locks the vault (clears key from memory).
    func lock() {
        symmetricKey = nil
        unlockTime   = nil
        isUnlocked   = false
        expiryTimer?.invalidate()
        expiryTimer = nil
    }

    /// Returns true if the master password has been set (salt exists in DB).
    var hasMasterPassword: Bool {
        DatabaseManager.shared.getSetting("pbkdf2_salt") != nil
    }

    /// Changes the master password: re-derives key, re-encrypts all data, updates stored token.
    func changeMasterPassword(current currentPassword: String, new newPassword: String) throws {
        guard
            let saltB64 = DatabaseManager.shared.getSetting("pbkdf2_salt"),
            let salt    = Data(base64Encoded: saltB64),
            let token   = DatabaseManager.shared.getSetting("verification_token")
        else { throw CryptoError.decryptionFailed }

        let oldKey = try CryptoManager.deriveKey(from: currentPassword, salt: salt)
        guard CryptoManager.verifyMasterPassword(token: token, key: oldKey) else {
            throw CryptoError.decryptionFailed
        }

        // New salt + new key
        let newSalt  = CryptoManager.generateSalt()
        let newKey   = try CryptoManager.deriveKey(from: newPassword, salt: newSalt)
        let newToken = try CryptoManager.createVerificationToken(key: newKey)

        // Re-encrypt all data
        try DatabaseManager.shared.reEncryptAll(oldKey: oldKey, newKey: newKey)

        // Persist new salt & token
        let db = DatabaseManager.shared
        db.setSetting("pbkdf2_salt", value: newSalt.base64EncodedString())
        db.setSetting("verification_token", value: newToken)

        // Keep session alive with new key
        unlock(key: newKey)
    }

    /// Call after switching to a different vault file.
    /// Locks the session and reloads settings (e.g. expiry hours) from the new vault.
    func vaultDidChange() {
        lock()
        loadExpiryHours()
    }

    // MARK: - Expiry

    func setExpiryHours(_ hours: Int) {
        expiryHours = hours
        DatabaseManager.shared.setSetting("expiry_hours", value: "\(hours)")
        // Restart timer if currently unlocked
        if isUnlocked { scheduleExpiryTimer() }
    }

    func checkAndLockIfExpired() {
        guard let unlockTime = unlockTime else { return }
        let elapsed = Date().timeIntervalSince(unlockTime) / 3600
        if elapsed >= Double(expiryHours) { lock() }
    }

    // MARK: - Biometric unlock

    /// Whether the device has biometrics enrolled and a saved key is available.
    var canUnlockWithBiometrics: Bool {
        BiometricKeyStore.isAvailable && BiometricKeyStore.hasKey
    }

    var biometryType: LABiometryType { BiometricKeyStore.biometryType }

    /// Tries to unlock with biometrics. Returns `true` on success.
    /// On failure (user cancel, no biometrics, key missing) returns `false` — caller
    /// should fall through to the master-password UI.
    @MainActor
    func unlockWithBiometrics() async -> Bool {
        do {
            let key = try await BiometricKeyStore.load(reason: "Déverrouiller My Pwd Tool")
            unlock(key: key)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Private

    private func unlock(key: SymmetricKey) {
        symmetricKey = key
        unlockTime   = Date()
        isUnlocked   = true
        scheduleExpiryTimer()
        // Persist key for biometric re-unlock (after expiry or app relaunch).
        BiometricKeyStore.save(key)
        populateCredentialStore()
    }

    /// Registers all login entries in the system's AutoFill credential identity store
    /// so they appear in the QuickType bar without opening the extension.
    private func populateCredentialStore() {
        guard let entries = try? DatabaseManager.shared.fetchAllEntries() else { return }
        var identities: [ASPasswordCredentialIdentity] = []
        for entry in entries where entry.entryType == .login {
            guard let website = entry.website, !website.isEmpty else { continue }
            let serviceID = ASCredentialServiceIdentifier(identifier: website, type: .URL)
            let identity  = ASPasswordCredentialIdentity(
                serviceIdentifier: serviceID,
                user: entry.username ?? "",
                recordIdentifier: entry.id.uuidString
            )
            identities.append(identity)
        }
        Task { try? await ASCredentialIdentityStore.shared.replaceCredentialIdentities(identities) }
    }

    private func scheduleExpiryTimer() {
        expiryTimer?.invalidate()
        let interval = TimeInterval(expiryHours) * 3600
        expiryTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            self?.lock()
        }
    }

    private func loadExpiryHours() {
        if let str = DatabaseManager.shared.getSetting("expiry_hours"),
           let hours = Int(str) {
            expiryHours = hours
        }
    }
}
