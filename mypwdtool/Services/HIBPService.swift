import Foundation
import CryptoKit

// MARK: - HIBPError

enum HIBPError: LocalizedError {
    case networkError(Error)
    case unexpectedResponse(Int)
    case noPassword

    var errorDescription: String? {
        switch self {
        case .networkError(let e):      return "Network error: \(e.localizedDescription)"
        case .unexpectedResponse(let c): return "HIBP returned HTTP \(c)"
        case .noPassword:               return "No password to check"
        }
    }
}

// MARK: - HIBPService

/// Checks whether a plaintext password appears in HaveIBeenPwned using the
/// k-anonymity API: only the first 5 hex chars of the SHA-1 hash are sent.
/// The password never leaves the device.
enum HIBPService {

    private static let staleDays: TimeInterval = 7 * 86_400

    // MARK: - Public API

    /// Returns the breach count for `password` (0 = clean, >0 = found in breaches).
    /// Uses k-anonymity: SHA-1 hash, send 5-char prefix, match suffix locally.
    static func checkPassword(_ password: String) async throws -> Int {
        guard !password.isEmpty else { throw HIBPError.noPassword }

        let sha1 = sha1Hex(of: password).uppercased()
        let prefix = String(sha1.prefix(5))
        let suffix = String(sha1.dropFirst(5))

        let url = URL(string: "https://api.pwnedpasswords.com/range/\(prefix)")!
        var request = URLRequest(url: url)
        request.setValue("mypwdtool-ios", forHTTPHeaderField: "User-Agent")
        request.setValue("true", forHTTPHeaderField: "Add-Padding")   // mitigates traffic analysis
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 15

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw HIBPError.networkError(error)
        }

        guard let http = response as? HTTPURLResponse else {
            throw HIBPError.unexpectedResponse(0)
        }
        guard http.statusCode == 200 else {
            throw HIBPError.unexpectedResponse(http.statusCode)
        }

        return parseResponse(data, suffix: suffix)
    }

    /// Returns true if the cached result is still fresh (< 7 days old).
    static func isFresh(checkedAt: Date?) -> Bool {
        guard let d = checkedAt else { return false }
        return Date().timeIntervalSince(d) < staleDays
    }

    // MARK: - Private

    private static func sha1Hex(of string: String) -> String {
        var sha1 = Insecure.SHA1()
        sha1.update(data: Data(string.utf8))
        return sha1.finalize().map { String(format: "%02X", $0) }.joined()
    }

    /// Parses HIBP range response lines ("SUFFIX:COUNT\r\n") and returns the
    /// count for our suffix, or 0 if not found.
    private static func parseResponse(_ data: Data, suffix: String) -> Int {
        let text = String(data: data, encoding: .utf8) ?? ""
        for line in text.components(separatedBy: "\n") {
            let parts = line.trimmingCharacters(in: .whitespacesAndNewlines)
                            .components(separatedBy: ":")
            guard parts.count == 2 else { continue }
            if parts[0].uppercased() == suffix {
                return Int(parts[1]) ?? 0
            }
        }
        return 0
    }
}
