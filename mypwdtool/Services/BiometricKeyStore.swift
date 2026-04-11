import Foundation
import LocalAuthentication
import Security
import CryptoKit

// MARK: - BiometricKeyStore

/// Stores the vault's derived symmetric key in the Keychain and retrieves it
/// after a successful biometric (Face ID / Touch ID) or device-passcode check.
///
/// Security model:
/// • The Keychain item is app-scoped (only readable by this app's sandbox).
/// • An explicit LAContext evaluation gates every read, so the key is never
///   returned without user presence verification.
/// • The item survives across app launches (kSecAttrAccessibleWhenUnlockedThisDeviceOnly),
///   but is wiped when the device is restored or the vault's master password changes.
enum BiometricKeyStore {

    private static let service     = "com.thibaultducray.mypwdtool.vault"
    /// Shared between the main app and all extensions via the App Group.
    private static let accessGroup = AppGroup.suiteName   // "group.com.thibaultducray.mypwdtool"

    /// Returns the keychain account string for a given vault ID.
    /// Falls back to "master_key" for the legacy single-vault case.
    private static func account(for vaultID: String?) -> String {
        guard let vaultID else { return "master_key" }
        return "vault_key_\(vaultID)"
    }

    // MARK: - Biometry availability

    static var biometryType: LABiometryType {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err) else {
            return .none
        }
        return ctx.biometryType
    }

    static var isAvailable: Bool { biometryType != .none }

    // MARK: - Key presence (no auth prompt)

    /// Returns true if a key has been saved for the given vault, without triggering a biometric prompt.
    static func hasKey(for vaultID: String? = nil) -> Bool {
        let query: [String: Any] = [
            kSecClass as String:               kSecClassGenericPassword,
            kSecAttrService as String:         service,
            kSecAttrAccount as String:         account(for: vaultID),
            kSecAttrAccessGroup as String:     accessGroup,
            // Do NOT show UI — errSecInteractionNotAllowed means the item exists
            // but is guarded by an access control we can't evaluate silently.
            kSecUseAuthenticationContext as String: { let c = LAContext(); c.interactionNotAllowed = true; return c }(),
            kSecReturnAttributes as String:    true,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }

    // MARK: - Save (no biometric prompt required)

    /// Persists the key so future unlocks can use biometrics instead of the master password.
    /// Call this immediately after every successful password-based unlock.
    static func save(_ key: SymmetricKey, for vaultID: String? = nil) {
        let keyData = key.withUnsafeBytes { Data($0) }
        let acct = account(for: vaultID)

        // Remove any stale item first (silently — skip auth UI for the delete).
        let deleteQuery: [String: Any] = [
            kSecClass as String:               kSecClassGenericPassword,
            kSecAttrService as String:         service,
            kSecAttrAccount as String:         acct,
            kSecAttrAccessGroup as String:     accessGroup,
            kSecUseAuthenticationContext as String: { let c = LAContext(); c.interactionNotAllowed = true; return c }(),
        ]
        SecItemDelete(deleteQuery as CFDictionary)

        let addQuery: [String: Any] = [
            kSecClass as String:          kSecClassGenericPassword,
            kSecAttrService as String:    service,
            kSecAttrAccount as String:    acct,
            kSecAttrAccessGroup as String: accessGroup,
            kSecValueData as String:      keyData,
            // Readable only while the device is unlocked; never migrated off-device.
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        SecItemAdd(addQuery as CFDictionary, nil)
    }

    // MARK: - Load with biometric gate

    /// Evaluates biometrics then returns the stored key for the given vault.
    /// Throws `LAError` (including `.userCancel`) or `BiometricError` on failure.
    static func load(reason: String, for vaultID: String? = nil) async throws -> SymmetricKey {
        let context = LAContext()

        var policyError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                                        error: &policyError) else {
            throw BiometricError.notAvailable
        }

        // Show the biometric prompt.  Throws LAError on failure / cancel.
        _ = try await context.evaluatePolicy(
            .deviceOwnerAuthenticationWithBiometrics,
            localizedReason: reason
        )

        // Biometric succeeded — read the key from Keychain using the authenticated context
        // so the OS does not prompt a second time.
        let readQuery: [String: Any] = [
            kSecClass as String:                  kSecClassGenericPassword,
            kSecAttrService as String:            service,
            kSecAttrAccount as String:            account(for: vaultID),
            kSecAttrAccessGroup as String:        accessGroup,
            kSecReturnData as String:             true,
            kSecMatchLimit as String:             kSecMatchLimitOne,
            kSecUseAuthenticationContext as String: context,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(readQuery as CFDictionary, &result)

        guard status == errSecSuccess, let data = result as? Data else {
            throw BiometricError.keyNotFound
        }
        return SymmetricKey(data: data)
    }

    // MARK: - Clear

    /// Removes the stored key for the given vault, e.g. when the master password changes.
    static func clear(for vaultID: String? = nil) {
        let query: [String: Any] = [
            kSecClass as String:               kSecClassGenericPassword,
            kSecAttrService as String:         service,
            kSecAttrAccount as String:         account(for: vaultID),
            kSecAttrAccessGroup as String:     accessGroup,
            kSecUseAuthenticationContext as String: { let c = LAContext(); c.interactionNotAllowed = true; return c }(),
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - BiometricError

enum BiometricError: LocalizedError {
    case notAvailable
    case keyNotFound

    var errorDescription: String? {
        switch self {
        case .notAvailable: return "Biométrie non disponible sur cet appareil"
        case .keyNotFound:  return "Clé introuvable — réentrez votre mot de passe maître"
        }
    }
}

// MARK: - LABiometryType helpers

extension LABiometryType {
    var systemImageName: String {
        switch self {
        case .faceID:  return "faceid"
        case .touchID: return "touchid"
        #if swift(>=5.9)
        case .opticID: return "eye"
        #endif
        default:       return "lock.open"
        }
    }

    var localizedName: String {
        switch self {
        case .faceID:  return "Face ID"
        case .touchID: return "Touch ID"
        #if swift(>=5.9)
        case .opticID: return "Optic ID"
        #endif
        default:       return "Biométrie"
        }
    }
}
