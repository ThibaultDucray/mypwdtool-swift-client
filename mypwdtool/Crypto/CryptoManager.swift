import Foundation
import CryptoKit
import CommonCrypto

// MARK: - CryptoError

enum CryptoError: LocalizedError {
    case keyDerivationFailed
    case encryptionFailed
    case decryptionFailed
    case invalidBase64
    case invalidData

    var errorDescription: String? {
        switch self {
        case .keyDerivationFailed: return "Échec de la dérivation de clé"
        case .encryptionFailed:    return "Échec du chiffrement"
        case .decryptionFailed:    return "Échec du déchiffrement — mot de passe maître incorrect ?"
        case .invalidBase64:       return "Données base64 invalides"
        case .invalidData:         return "Données invalides"
        }
    }
}

// MARK: - CryptoManager

/// All encryption/decryption using AES-256-GCM.
/// Key derivation via PBKDF2-SHA256 (100 000 iterations).
final class CryptoManager {

    // Known plaintext used to verify the master password
    private static let verificationPlaintext = "mypwdtool-verify-v1"

    // MARK: - Key Derivation

    /// Derives a 256-bit AES key from a master password and salt using PBKDF2-SHA256.
    static func deriveKey(from password: String, salt: Data) throws -> SymmetricKey {
        guard let passwordData = password.data(using: .utf8) else {
            throw CryptoError.keyDerivationFailed
        }
        var derivedKey = Data(count: 32) // 256-bit
        let iterations: UInt32 = 100_000

        let result = derivedKey.withUnsafeMutableBytes { derivedKeyBytes in
            salt.withUnsafeBytes { saltBytes in
                passwordData.withUnsafeBytes { passwordBytes in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passwordBytes.baseAddress, passwordData.count,
                        saltBytes.baseAddress, salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        iterations,
                        derivedKeyBytes.baseAddress, 32
                    )
                }
            }
        }

        guard result == kCCSuccess else { throw CryptoError.keyDerivationFailed }
        return SymmetricKey(data: derivedKey)
    }

    /// Generates a cryptographically random 32-byte salt.
    static func generateSalt() -> Data {
        var salt = Data(count: 32)
        _ = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        return salt
    }

    // MARK: - Encrypt / Decrypt

    /// Encrypts a plaintext string and returns a base64-encoded ciphertext (nonce + tag + ciphertext).
    static func encrypt(_ plaintext: String, key: SymmetricKey) throws -> String {
        guard let data = plaintext.data(using: .utf8) else { throw CryptoError.invalidData }
        do {
            let sealedBox = try AES.GCM.seal(data, using: key)
            // combined = nonce (12 bytes) + ciphertext + tag (16 bytes)
            guard let combined = sealedBox.combined else { throw CryptoError.encryptionFailed }
            return combined.base64EncodedString()
        } catch {
            throw CryptoError.encryptionFailed
        }
    }

    /// Decrypts a base64-encoded ciphertext and returns the plaintext string.
    static func decrypt(_ base64Ciphertext: String, key: SymmetricKey) throws -> String {
        guard let combined = Data(base64Encoded: base64Ciphertext) else {
            throw CryptoError.invalidBase64
        }
        do {
            let sealedBox = try AES.GCM.SealedBox(combined: combined)
            let decrypted = try AES.GCM.open(sealedBox, using: key)
            guard let plaintext = String(data: decrypted, encoding: .utf8) else {
                throw CryptoError.invalidData
            }
            return plaintext
        } catch let e as CryptoError {
            throw e
        } catch {
            throw CryptoError.decryptionFailed
        }
    }

    // MARK: - Verification Token

    /// Creates an encrypted verification token from the known plaintext.
    static func createVerificationToken(key: SymmetricKey) throws -> String {
        try encrypt(verificationPlaintext, key: key)
    }

    /// Returns true if decryption of the token yields the expected plaintext.
    static func verifyMasterPassword(token: String, key: SymmetricKey) -> Bool {
        guard let decrypted = try? decrypt(token, key: key) else { return false }
        return decrypted == verificationPlaintext
    }

    // MARK: - Re-encryption (master password change)

    /// Re-encrypts a single base64 ciphertext from oldKey to newKey.
    static func reEncrypt(_ base64Ciphertext: String, oldKey: SymmetricKey, newKey: SymmetricKey) throws -> String {
        let plaintext = try decrypt(base64Ciphertext, key: oldKey)
        return try encrypt(plaintext, key: newKey)
    }
}
