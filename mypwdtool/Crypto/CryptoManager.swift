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
    case tamperedData

    var errorDescription: String? {
        switch self {
        case .keyDerivationFailed: return "Échec de la dérivation de clé"
        case .encryptionFailed:    return "Échec du chiffrement"
        case .decryptionFailed:    return "Échec du déchiffrement — mot de passe maître incorrect ?"
        case .invalidBase64:       return "Données base64 invalides"
        case .invalidData:         return "Données invalides"
        case .tamperedData:        return "Données corrompues ou falsifiées"
        }
    }
}

// MARK: - CryptoManager

final class CryptoManager {

    // v0 verification plaintext (kept for migration)
    private static let verificationPlaintext = "mypwdtool-verify-v1"

    // Version byte written at the start of every v1 blob
    private static let v1Version: UInt8 = 0x01

    // MARK: - Key derivation

    /// Derives a 256-bit key from a master password and salt via PBKDF2-SHA256.
    /// - Parameters:
    ///   - iterations: 100_000 for v0 vaults; 400_000 for v1 vaults.
    static func deriveKey(from password: String, salt: Data, iterations: Int = 100_000) throws -> SymmetricKey {
        guard let passwordData = password.data(using: .utf8) else {
            throw CryptoError.keyDerivationFailed
        }
        var derivedKey = Data(count: 32)
        let result = derivedKey.withUnsafeMutableBytes { dkBytes in
            salt.withUnsafeBytes { saltBytes in
                passwordData.withUnsafeBytes { pwdBytes in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        pwdBytes.baseAddress, passwordData.count,
                        saltBytes.baseAddress, salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        UInt32(iterations),
                        dkBytes.baseAddress, 32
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

    // MARK: - DEK (Data Encryption Key)

    /// Generates a cryptographically random 256-bit DEK.
    static func generateDEK() -> SymmetricKey {
        SymmetricKey(size: .bits256)
    }

    /// Wraps a DEK under a KEK using AES-GCM. Returns the combined sealed-box bytes.
    static func wrapDEK(_ dek: SymmetricKey, withKEK kek: SymmetricKey) throws -> Data {
        let dekBytes = dek.withUnsafeBytes { Data($0) }
        do {
            let sealed = try AES.GCM.seal(dekBytes, using: kek)
            guard let combined = sealed.combined else { throw CryptoError.encryptionFailed }
            return combined
        } catch let e as CryptoError { throw e }
        catch { throw CryptoError.encryptionFailed }
    }

    /// Unwraps a DEK that was wrapped with `wrapDEK`.
    /// Throws `decryptionFailed` if the KEK is wrong or data is tampered.
    static func unwrapDEK(_ wrappedDEK: Data, withKEK kek: SymmetricKey) throws -> SymmetricKey {
        do {
            let sealed = try AES.GCM.SealedBox(combined: wrappedDEK)
            let dekBytes = try AES.GCM.open(sealed, using: kek)
            return SymmetricKey(data: dekBytes)
        } catch let e as CryptoError { throw e }
        catch { throw CryptoError.decryptionFailed }
    }

    // MARK: - V1 encrypt / decrypt (DEK + AAD)

    /// Encrypts plaintext with AAD. Blob format: [0x01][nonce:12][ciphertext][tag:16], base64-encoded.
    static func encryptV1(_ plaintext: String, key: SymmetricKey, aad: Data) throws -> String {
        guard let data = plaintext.data(using: .utf8) else { throw CryptoError.invalidData }
        do {
            let sealed = try AES.GCM.seal(data, using: key, authenticating: aad)
            guard let combined = sealed.combined else { throw CryptoError.encryptionFailed }
            // Prepend version byte
            var blob = Data([v1Version])
            blob.append(combined)
            return blob.base64EncodedString()
        } catch let e as CryptoError { throw e }
        catch { throw CryptoError.encryptionFailed }
    }

    /// Decrypts a v1 blob produced by `encryptV1`.
    static func decryptV1(_ base64Blob: String, key: SymmetricKey, aad: Data) throws -> String {
        guard var blob = Data(base64Encoded: base64Blob) else { throw CryptoError.invalidBase64 }
        guard blob.count >= 1 + 12 + 16, blob[0] == v1Version else { throw CryptoError.invalidData }
        blob.removeFirst() // strip version byte
        do {
            let sealed = try AES.GCM.SealedBox(combined: blob)
            let plainData = try AES.GCM.open(sealed, using: key, authenticating: aad)
            guard let plaintext = String(data: plainData, encoding: .utf8) else { throw CryptoError.invalidData }
            return plaintext
        } catch let e as CryptoError { throw e }
        catch { throw CryptoError.tamperedData }
    }

    // MARK: - AAD construction

    /// Builds the AAD bytes for a v1 field blob.
    static func aad(vaultID: UUID, entryID: UUID, fieldName: String) -> Data {
        Data("\(vaultID.uuidString)|\(entryID.uuidString)|\(fieldName)".utf8)
    }

    // MARK: - V0 encrypt / decrypt (kept for migration)

    /// V0 encrypt — direct AES-GCM, no version byte, no AAD.
    static func encrypt(_ plaintext: String, key: SymmetricKey) throws -> String {
        guard let data = plaintext.data(using: .utf8) else { throw CryptoError.invalidData }
        do {
            let sealed = try AES.GCM.seal(data, using: key)
            guard let combined = sealed.combined else { throw CryptoError.encryptionFailed }
            return combined.base64EncodedString()
        } catch let e as CryptoError { throw e }
        catch { throw CryptoError.encryptionFailed }
    }

    /// V0 decrypt — no version byte, no AAD.
    static func decrypt(_ base64Ciphertext: String, key: SymmetricKey) throws -> String {
        guard let combined = Data(base64Encoded: base64Ciphertext) else { throw CryptoError.invalidBase64 }
        do {
            let sealed = try AES.GCM.SealedBox(combined: combined)
            let plainData = try AES.GCM.open(sealed, using: key)
            guard let plaintext = String(data: plainData, encoding: .utf8) else { throw CryptoError.invalidData }
            return plaintext
        } catch let e as CryptoError { throw e }
        catch { throw CryptoError.decryptionFailed }
    }

    // MARK: - V0 verification token (kept for v0 migration path)

    static func createVerificationToken(key: SymmetricKey) throws -> String {
        try encrypt(verificationPlaintext, key: key)
    }

    static func verifyMasterPassword(token: String, key: SymmetricKey) -> Bool {
        (try? decrypt(token, key: key)) == verificationPlaintext
    }
}
