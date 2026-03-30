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
    }

    /// Attempts to unlock with the provided password. Returns true on success.
    @discardableResult
    func unlock(password: String) throws -> Bool {
        let db = DatabaseManager.shared

        // ── V1 path ──────────────────────────────────────────────────────────
        if db.isV1Schema {
            if db.hasWrappedDEK {
                // Normal v1 unlock: derive KEK, unwrap DEK
                guard let params = db.getKDFParams(), let wrappedDEK = db.getWrappedDEK() else {
                    return false
                }
                let kek = try CryptoManager.deriveKey(from: password, salt: params.salt,
                                                      iterations: params.iterations)
                let dek = try CryptoManager.unwrapDEK(wrappedDEK, withKEK: kek)
                unlock(key: dek)
                return true
            } else {
                // Schema was migrated but no wrapped DEK yet (first unlock after v0→v1 schema migration).
                // Fall through to v0 verify, then create DEK and migrate entries.
                return try migrateV0Vault(password: password, db: db)
            }
        }

        // ── V0 path (schema not yet migrated — should not normally happen post-install) ──
        return try migrateV0Vault(password: password, db: db)
    }

    /// Locks the vault (clears DEK from memory).
    func lock() {
        symmetricKey = nil
        unlockTime   = nil
        isUnlocked   = false
        expiryTimer?.invalidate()
        expiryTimer = nil
    }

    var hasMasterPassword: Bool {
        let db = DatabaseManager.shared
        if db.isV1Schema { return db.hasWrappedDEK }
        return DatabaseManager.shared.getSetting("pbkdf2_salt") != nil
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

        BiometricKeyStore.clear()
        unlock(key: dek)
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
        if elapsed >= Double(expiryHours) { lock() }
    }

    // MARK: - Biometric unlock

    var canUnlockWithBiometrics: Bool {
        BiometricKeyStore.isAvailable && BiometricKeyStore.hasKey
    }

    var biometryType: LABiometryType { BiometricKeyStore.biometryType }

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
        BiometricKeyStore.save(key)
        populateCredentialStore()
    }

    /// V0 vault unlock + one-shot migration to v1.
    /// Reads the v0 salt+token from the settings table, verifies the password,
    /// then creates a DEK, re-encrypts all entries, and stores v1 keys.
    private func migrateV0Vault(password: String, db: DatabaseManager) throws -> Bool {
        guard
            let saltB64 = db.getSetting("pbkdf2_salt"),
            let salt    = Data(base64Encoded: saltB64),
            let token   = db.getSetting("verification_token")
        else { return false }

        let v0Key = try CryptoManager.deriveKey(from: password, salt: salt, iterations: 100_000)
        guard CryptoManager.verifyMasterPassword(token: token, key: v0Key) else { return false }

        // Generate v1 keys
        let newSalt    = CryptoManager.generateSalt()
        let kek        = try CryptoManager.deriveKey(from: password, salt: newSalt, iterations: 400_000)
        let dek        = CryptoManager.generateDEK()
        let wrappedDEK = try CryptoManager.wrapDEK(dek, withKEK: kek)
        let vaultID    = db.vaultID ?? UUID()   // reuse existing if schema was already seeded

        // Migrate all entry blobs from v0Key → DEK
        try db.migrateEntriesV0toV1(v0Key: v0Key, dek: dek, vaultID: vaultID)

        // Persist v1 keys and clean up v0 settings
        db.saveV1Keys(vaultID: vaultID, kdfSalt: newSalt, kdfIterations: 400_000, wrappedDEK: wrappedDEK)
        db.setSetting("pbkdf2_salt", value: "")          // neutralise; schema keeps the column
        db.setSetting("verification_token", value: "")

        unlock(key: dek)
        return true
    }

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
