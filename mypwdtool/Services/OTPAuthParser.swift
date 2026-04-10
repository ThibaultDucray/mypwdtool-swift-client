import Foundation

/// Parses otpauth:// URIs as produced by most 2FA QR codes.
/// Format: otpauth://totp/<label>?secret=BASE32&issuer=...
enum OTPAuthParser {

    /// Returns the base32 TOTP secret from an otpauth:// URI, or nil if invalid.
    static func secret(from uri: String) -> String? {
        guard let url = URL(string: uri),
              url.scheme == "otpauth",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let secret = components.queryItems?.first(where: { $0.name == "secret" })?.value,
              !secret.isEmpty
        else { return nil }
        return secret.uppercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "")
    }
}
