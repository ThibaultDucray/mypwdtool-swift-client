import Foundation
import CryptoKit
import Combine
import AuthenticationServices
import LocalAuthentication

// MARK: - MasterPasswordManager

/// Holds the vault's DEK in memory. Never persists the master password or DEK.
final class MasterPasswordManager: ObservableObject {

    static let shared = MasterPasswordManager()

    @Published private(set) var isUnlocked: Bool = false
    @Published private(set) var expiryHours: Int = AppSettings.defaultExpiryHours

    private var symmetricKey: SymmetricKey?   // DEK while unlocked
    private var unlockTime: Date?
    private var expiryTimer: Timer?

    private init() {
        loadExpiryHours()
    }

    // MARK: - Public API

    var key: SymmetricKey? { symmetricKey }

    /// First-time vault setup: generate DEK, derive KEK, wrap DEK, store.
    func setupMasterPassword(_ password: String) throws {
        let salt = CryptoManager.generateSalt()
        let kek  = try CryptoManager.deriveKey(from: password, salt: salt, iterations: 400_000)
        let dek  = CryptoManager.generateDEK()
        let wrappedDEK = try CryptoManager.wrapDEK(dek, withKEK: kek)
        let vaultID = UUID()

        let db = DatabaseManager.shared
        db.saveV1Keys(vaultID: vaultID, kdfSalt: salt, kdfIterations: 400_000, wrappedDEK: wrappedDEK)

        unlock(key: dek)
        SecurityEventLogger.shared.log(.vaultUnlocked)
    }

    /// Attempts to unlock with the provided password. Returns true on success.
    @discardableResult
    func unlock(password: String) throws -> Bool {
        let db = DatabaseManager.shared
        guard let params = db.getKDFParams(), let wrappedDEK = db.getWrappedDEK() else {
            return false
        }
        print("[Unlock] KDF salt prefix: \(params.salt.prefix(4).map { String(format: "%02x", $0) }.joined())")
        print("[Unlock] iterations: \(params.iterations)")
        print("[Unlock] wrappedDEK prefix: \(wrappedDEK.prefix(8).map { String(format: "%02x", $0) }.joined())")
        let kek = try CryptoManager.deriveKey(from: password, salt: params.salt,
                                              iterations: params.iterations)
        let dek = try CryptoManager.unwrapDEK(wrappedDEK, withKEK: kek)
        let dekBytes = dek.withUnsafeBytes { Data($0) }
        print("[Unlock] DEK prefix: \(dekBytes.prefix(4).map { String(format: "%02x", $0) }.joined())")
        unlock(key: dek)
        SecurityEventLogger.shared.log(.vaultUnlocked)
        return true
    }

    /// Locks the vault (clears DEK from memory).
    func lock() {
        SecurityEventLogger.shared.log(.vaultLocked)
        symmetricKey = nil
        unlockTime   = nil
        isUnlocked   = false
        expiryTimer?.invalidate()
        expiryTimer = nil
    }

    var hasMasterPassword: Bool {
        DatabaseManager.shared.hasWrappedDEK
    }

    /// Changes master password: derives old KEK, unwraps DEK, derives new KEK, rewraps.
    /// No entry re-encryption needed in v1.
    func changeMasterPassword(current currentPassword: String, new newPassword: String) throws {
        let db = DatabaseManager.shared
        guard db.isV1Schema, db.hasWrappedDEK,
              let vaultID  = db.vaultID,
              let params   = db.getKDFParams(),
              let wrapped  = db.getWrappedDEK()
        else { throw CryptoError.decryptionFailed }

        let oldKEK = try CryptoManager.deriveKey(from: currentPassword, salt: params.salt,
                                                  iterations: params.iterations)
        let dek    = try CryptoManager.unwrapDEK(wrapped, withKEK: oldKEK)

        let newSalt    = CryptoManager.generateSalt()
        let newKEK     = try CryptoManager.deriveKey(from: newPassword, salt: newSalt, iterations: 400_000)
        let newWrapped = try CryptoManager.wrapDEK(dek, withKEK: newKEK)

        db.rewrapDEK(vaultID: vaultID, newKDFSalt: newSalt, newIterations: 400_000,
                     newWrappedDEK: newWrapped)

        BiometricKeyStore.clear(for: vaultID.uuidString)
        unlock(key: dek)
        SecurityEventLogger.shared.log(.masterPasswordChanged)
    }

    /// Call after switching to a different vault file.
    func vaultDidChange() {
        lock()
        loadExpiryHours()
    }

    // MARK: - Expiry

    func setExpiryHours(_ hours: Int) {
        expiryHours = hours
        DatabaseManager.shared.setSetting("expiry_hours", value: "\(hours)")
        if isUnlocked { scheduleExpiryTimer() }
    }

    func checkAndLockIfExpired() {
        guard let unlockTime = unlockTime else { return }
        let elapsed = Date().timeIntervalSince(unlockTime) / 3600
        if elapsed >= Double(expiryHours) {
            SecurityEventLogger.shared.log(.vaultLockedExpiry)
            symmetricKey = nil
            self.unlockTime = nil
            isUnlocked = false
            expiryTimer?.invalidate()
            expiryTimer = nil
        }
    }

    // MARK: - Biometric unlock

    var canUnlockWithBiometrics: Bool {
        let vaultID = DatabaseManager.shared.vaultID?.uuidString
        return BiometricKeyStore.isAvailable && BiometricKeyStore.hasKey(for: vaultID)
    }

    var biometryType: LABiometryType { BiometricKeyStore.biometryType }

    @MainActor
    func unlockWithBiometrics() async -> Bool {
        let vaultID = DatabaseManager.shared.vaultID?.uuidString
        do {
            let key = try await BiometricKeyStore.load(reason: String(localized: "Unlock My Pwd Tool"), for: vaultID)
            unlock(key: key)
            SecurityEventLogger.shared.log(.vaultUnlockedBiometric)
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
        let vaultID = DatabaseManager.shared.vaultID?.uuidString
        BiometricKeyStore.save(key, for: vaultID)
        DatabaseManager.shared.flushToAppGroup()
        SecurityEventLogger.shared.flushPendingEvents()
        populateCredentialStore()
    }

    private func populateCredentialStore() {
        guard let entries = try? DatabaseManager.shared.fetchAllEntries() else { return }
        var identities: [ASPasswordCredentialIdentity] = []
        for entry in entries where entry.entryType == .login && entry.encryptedPassword != nil {
            guard let website = entry.website, !website.isEmpty else { continue }
            let user = (entry.username?.isEmpty == false) ? entry.username! : entry.name
            let serviceID = ASCredentialServiceIdentifier(identifier: website, type: .URL)
            let identity  = ASPasswordCredentialIdentity(
                serviceIdentifier: serviceID,
                user: user,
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
