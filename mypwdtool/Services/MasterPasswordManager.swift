import Foundation
import CryptoKit
import Combine
import AuthenticationServices
import LocalAuthentication

// MARK: - MasterPasswordManager

/// Holds the vault's DEK in memory. Never persists the master password or DEK.
/// Same reasoning as `DatabaseManager`'s own `@MainActor` (2026-07-29) — this class touches
/// `DatabaseManager.shared` directly in several places, so the same compiler-enforced guarantee
/// applies here.
@MainActor
final class MasterPasswordManager: ObservableObject {

    static let shared = MasterPasswordManager()

    @Published private(set) var isUnlocked: Bool = false
    /// How often the app session locks and requires re-authentication (password OR biometric).
    @Published private(set) var biometricExpiryHours: Int = AppSettings.defaultExpiryHours
    /// Hard requirement: master password must be typed at least this often. Biometric unlock
    /// is only offered while within this window — once it elapses, biometric is hidden and
    /// the user must type the real password, which then resets the window.
    @Published private(set) var passwordExpiryDays: Int = AppSettings.defaultPasswordExpiryDays

    private var symmetricKey: SymmetricKey?   // DEK while unlocked
    private var unlockTime: Date?
    private var expiryTimer: Timer?
    /// Persisted (non-sensitive) timestamp of the last successful PASSWORD-based unlock.
    /// Never updated by a biometric unlock — that's what makes the two timers independent.
    private var lastPasswordAuthAt: Date?

    private init() {
        // Reload whenever the vault actually finishes opening, rather than trying to call
        // `loadSettings()` right before every place that might open it (initial launch, a vault
        // switch, VaultAccessCoordinator reopening after a release/reclaim cycle) — those call
        // sites don't reliably run *after* the open completes. This fixes a real bug: at
        // singleton construction (the line below, before this fix) `DatabaseManager` isn't open
        // yet, so `loadSettings()` always silently fell back to defaults and nothing ever
        // reloaded it afterward on an ordinary launch.
        // NotificationCenter's callback closure isn't itself @MainActor-isolated as far as the
        // compiler is concerned, even with queue: .main guaranteeing it actually runs on the
        // main thread at runtime — a known friction point with this kind of legacy,
        // concurrency-unaware callback API. Hop explicitly rather than fight it.
        NotificationCenter.default.addObserver(
            forName: .databaseDidOpen, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.loadSettings() }
        }
        loadSettings()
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

        unlock(key: dek, viaPassword: true)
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
        unlock(key: dek, viaPassword: true)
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
        unlock(key: dek, viaPassword: true)
        SecurityEventLogger.shared.log(.masterPasswordChanged)
    }

    /// Call after switching to a different vault file. Settings reload automatically once the
    /// new vault actually finishes opening (see the `.databaseDidOpen` observer in `init()`) —
    /// not here, since this runs before the caller opens the new vault file.
    func vaultDidChange() {
        lock()
    }

    // MARK: - Expiry

    func setBiometricExpiryHours(_ hours: Int) {
        biometricExpiryHours = hours
        DatabaseManager.shared.setSetting("biometric_expiry_hours", value: "\(hours)")
        if isUnlocked { scheduleExpiryTimer() }
    }

    func setPasswordExpiryDays(_ days: Int) {
        passwordExpiryDays = days
        DatabaseManager.shared.setSetting("password_expiry_days", value: "\(days)")
    }

    func checkAndLockIfExpired() {
        guard let unlockTime = unlockTime else { return }
        let elapsed = Date().timeIntervalSince(unlockTime) / 3600
        if elapsed >= Double(biometricExpiryHours) {
            SecurityEventLogger.shared.log(.vaultLockedExpiry)
            symmetricKey = nil
            self.unlockTime = nil
            isUnlocked = false
            expiryTimer?.invalidate()
            expiryTimer = nil
        }
    }

    // MARK: - Biometric unlock

    /// False once `passwordExpiryDays` has elapsed since the last PASSWORD unlock, even if a
    /// biometric key is still stored — this is the hard gate that stops biometric from ever
    /// substituting for the password requirement. The user must type the real password to
    /// clear it, which refreshes `lastPasswordAuthAt` and re-enables biometric again.
    var canUnlockWithBiometrics: Bool {
        let vaultID = DatabaseManager.shared.vaultID?.uuidString
        guard BiometricKeyStore.isAvailable, BiometricKeyStore.hasKey(for: vaultID) else { return false }
        guard let last = lastPasswordAuthAt else { return false }
        let daysSince = Date().timeIntervalSince(last) / 86400
        return daysSince < Double(passwordExpiryDays)
    }

    var biometryType: LABiometryType { BiometricKeyStore.biometryType }

    @MainActor
    func unlockWithBiometrics() async -> Bool {
        let vaultID = DatabaseManager.shared.vaultID?.uuidString
        do {
            let key = try await BiometricKeyStore.load(reason: String(localized: "Unlock My Pwd Tool"), for: vaultID)
            unlock(key: key, viaPassword: false)
            SecurityEventLogger.shared.log(.vaultUnlockedBiometric)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Private

    /// `viaPassword` is true only when the caller just verified the real master password
    /// (setup, password unlock, or a password change). Only then do we refresh
    /// `lastPasswordAuthAt` (the X-day hard requirement) and re-save the biometric key —
    /// a biometric-based unlock must never touch either, or it would silently extend its own
    /// window indefinitely and defeat the point of a separate password requirement.
    private func unlock(key: SymmetricKey, viaPassword: Bool) {
        symmetricKey = key
        unlockTime   = Date()
        isUnlocked   = true
        scheduleExpiryTimer()
        let vaultID = DatabaseManager.shared.vaultID?.uuidString
        if viaPassword {
            lastPasswordAuthAt = Date()
            persistLastPasswordAuthAt()
            BiometricKeyStore.save(key, for: vaultID)
        }
        SecurityEventLogger.shared.flushPendingEvents()
        populateCredentialStore()
    }

    private func populateCredentialStore() {
        guard let entries = try? DatabaseManager.shared.fetchActiveEntries() else { return }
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
        let interval = TimeInterval(biometricExpiryHours) * 3600
        expiryTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            // Same non-isolated-closure friction as the .databaseDidOpen observer in init(). A
            // weak `self` captured a second time inside the nested Task is a mutable capture
            // across concurrency domains, which Swift 6 rejects — resolve it once to a strong,
            // immutable local first (Swift 6 language mode error, reported live 2026-07-30).
            guard let self else { return }
            Task { @MainActor in self.lock() }
        }
    }

    private func loadSettings() {
        if let str = DatabaseManager.shared.getSetting("biometric_expiry_hours"),
           let hours = Int(str) {
            biometricExpiryHours = hours
        } else if let legacy = DatabaseManager.shared.getSetting("expiry_hours"),
                  let hours = Int(legacy) {
            // Migrate the old single "expiry_hours" setting from before the two timers
            // were split apart (2026-07-15) — it mapped most closely to the biometric one.
            biometricExpiryHours = hours
        }
        if let str = DatabaseManager.shared.getSetting("password_expiry_days"),
           let days = Int(str) {
            passwordExpiryDays = days
        }
        if let str = DatabaseManager.shared.getSetting("password_last_auth_at"),
           let date = ISO8601DateFormatter().date(from: str) {
            lastPasswordAuthAt = date
        }
    }

    private func persistLastPasswordAuthAt() {
        guard let date = lastPasswordAuthAt else { return }
        DatabaseManager.shared.setSetting("password_last_auth_at",
                                           value: ISO8601DateFormatter().string(from: date))
    }
}
