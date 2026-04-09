import Foundation

// MARK: - PasswordStrength
// Core type: Foundation-only, Sendable, no actor isolation.
// SwiftUI extension (color) is in PasswordStrength+SwiftUI.swift.

enum PasswordStrength: Int, CaseIterable, Comparable, Sendable {
    case veryWeak   = 0
    case weak       = 1
    case fair       = 2
    case strong     = 3
    case veryStrong = 4

    nonisolated static func < (lhs: PasswordStrength, rhs: PasswordStrength) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    nonisolated var label: String {
        switch self {
        case .veryWeak:   return String(localized: "Very weak")
        case .weak:       return String(localized: "Weak")
        case .fair:       return String(localized: "Fair")
        case .strong:     return String(localized: "Strong")
        case .veryStrong: return String(localized: "Very strong")
        }
    }

    /// Passwords rated below this threshold are reported as "weak" in the health audit.
    nonisolated static let auditThreshold: PasswordStrength = .strong

    // MARK: - Scoring

    /// Scores a plaintext password. Returns nil for empty strings (no password set).
    nonisolated static func score(_ password: String) -> PasswordStrength? {
        guard !password.isEmpty else { return nil }

        var points = 0
        let len = password.count

        // — Length —
        if len >= 8  { points += 1 }
        if len >= 12 { points += 1 }
        if len >= 16 { points += 1 }

        // — Character variety —
        let hasUpper   = password.contains { $0.isUppercase }
        let hasLower   = password.contains { $0.isLowercase }
        let hasDigit   = password.contains { $0.isNumber }
        let hasSpecial = password.contains { !$0.isLetter && !$0.isNumber }

        var variety = 0
        if hasUpper   { variety += 1 }
        if hasLower   { variety += 1 }
        if hasDigit   { variety += 1 }
        if hasSpecial { variety += 1 }
        if variety >= 3 { points += 1 }
        if variety == 4 { points += 1 }

        // — Penalties —
        if Set(password).count == 1 { return .veryWeak }

        let chars = Array(password.unicodeScalars)
        var seqRun = 0
        for i in 1..<chars.count {
            if chars[i].value == chars[i - 1].value + 1 { seqRun += 1 }
        }
        if seqRun >= len - 2 { points = max(0, points - 2) }

        if len < 6 { points = max(0, points - 2) }

        let clamped = max(0, min(4, points))
        return PasswordStrength(rawValue: clamped) ?? .veryWeak
    }
}
