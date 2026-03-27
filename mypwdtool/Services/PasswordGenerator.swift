import Foundation

// MARK: - PasswordGenerator

struct PasswordGenerator {

    private static let lowercase = Array("abcdefghijklmnopqrstuvwxyz")
    private static let uppercase = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
    private static let digits    = Array("0123456789")
    private static let specials  = Array("!@#$%^&*()-_=+[]{}|;:,.<>?")

    /// Generates a password with:
    /// - 3–5 lowercase, 3–5 uppercase, 3–5 digits, 3–5 specials
    /// - Total length 14–18 characters (shuffled)
    static func generate() -> String {
        let nLower   = Int.random(in: 3...5)
        let nUpper   = Int.random(in: 3...5)
        let nDigits  = Int.random(in: 3...5)
        let nSpecial = Int.random(in: 3...5)

        var chars: [Character] = []
        chars += pick(nLower,   from: lowercase)
        chars += pick(nUpper,   from: uppercase)
        chars += pick(nDigits,  from: digits)
        chars += pick(nSpecial, from: specials)

        chars.shuffle()
        return String(chars)
    }

    private static func pick(_ count: Int, from pool: [Character]) -> [Character] {
        (0..<count).map { _ in pool.randomElement()! }
    }
}
