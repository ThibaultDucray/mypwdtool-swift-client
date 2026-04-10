import Foundation
import CryptoKit

// MARK: - TOTPGenerator

/// RFC 6238 TOTP / RFC 4226 HOTP implementation.
/// Pure Swift, no third-party dependencies.
enum TOTPGenerator {

    // MARK: - Public

    /// Generate the current 6-digit TOTP code for a base32-encoded secret.
    static func generate(base32Secret: String, digits: Int = 6, period: TimeInterval = 30) -> String? {
        guard let secretData = decodeBase32(base32Secret) else { return nil }
        let counter = UInt64(Date().timeIntervalSince1970 / period)
        return hotp(secret: secretData, counter: counter, digits: digits)
    }

    /// Seconds remaining in the current 30-second window.
    static func secondsRemaining(period: TimeInterval = 30) -> Int {
        let now = Date().timeIntervalSince1970
        return Int(period - now.truncatingRemainder(dividingBy: period))
    }

    /// Fraction of the current window elapsed (0 → 1).
    static func progress(period: TimeInterval = 30) -> Double {
        let now = Date().timeIntervalSince1970
        return (now.truncatingRemainder(dividingBy: period)) / period
    }

    // MARK: - HOTP (RFC 4226)

    static func hotp(secret: Data, counter: UInt64, digits: Int = 6) -> String? {
        var bigEndianCounter = counter.bigEndian
        let counterData = Data(bytes: &bigEndianCounter, count: 8)

        let key = SymmetricKey(data: secret)
        let mac = HMAC<Insecure.SHA1>.authenticationCode(for: counterData, using: key)
        let hmac = Data(mac)

        // Dynamic truncation
        let offset = Int(hmac[hmac.count - 1] & 0x0f)
        let truncated = ((Int(hmac[offset])     & 0x7f) << 24)
                      | ( Int(hmac[offset + 1])          << 16)
                      | ( Int(hmac[offset + 2])          <<  8)
                      |   Int(hmac[offset + 3])
        let divisor  = Int(pow(10.0, Double(digits)))
        let code     = truncated % divisor
        return String(format: "%0\(digits)d", code)
    }

    // MARK: - Base32 decode (RFC 4648, case-insensitive, padding optional)

    static func decodeBase32(_ input: String) -> Data? {
        let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
        // Strip spaces/dashes/padding used by some authenticator apps
        let clean = input.uppercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "=", with: "")

        var bits  = 0
        var value = 0
        var output = Data()

        for char in clean {
            guard let idx = alphabet.firstIndex(of: char) else { return nil }
            let charValue = alphabet.distance(from: alphabet.startIndex, to: idx)
            value = (value << 5) | charValue
            bits  += 5
            if bits >= 8 {
                bits  -= 8
                output.append(UInt8((value >> bits) & 0xff))
            }
        }
        return output.isEmpty ? nil : output
    }
}
