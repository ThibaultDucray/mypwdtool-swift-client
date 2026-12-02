import Foundation

// MARK: - PasswordGeneratorOptions

enum PasswordMode: String, CaseIterable, Identifiable, Codable {
    case random
    case numeric
    case passphrase

    var id: String { rawValue }
}

/// "Simple" is the set most websites accept without complaint; "Complex" adds brackets/quotes/
/// pipe/backslash characters that a surprising number of login forms still reject outright —
/// kept as an opt-in rather than the default after the recurring "special characters not
/// allowed" complaint pattern (the German user feedback 2026-11-23 among others).
enum SpecialCharsLevel: String, CaseIterable, Identifiable, Codable {
    case none
    case simple
    case complex

    var id: String { rawValue }
}

/// Languages with a bundled passphrase wordlist. Other UI languages (it/nl/pt) fall back to
/// English until a vetted wordlist is sourced for them too (feedback 2026-11-24).
enum PassphraseLanguage: String, CaseIterable, Identifiable, Codable {
    case en, fr, de, es

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .en: return "English"
        case .fr: return "Français"
        case .de: return "Deutsch"
        case .es: return "Español"
        }
    }

    var words: [String] {
        switch self {
        case .en: return PassphraseWordList.words
        case .fr: return PassphraseWordListFR.words
        case .de: return PassphraseWordListDE.words
        case .es: return PassphraseWordListES.words
        }
    }

    /// Picks the passphrase language matching the app's UI language (Settings' "appLanguage"
    /// AppStorage key, or the system locale when that's set to "System default"), falling back to
    /// English when there's no wordlist for that language yet.
    static func matchingUI(appLanguageCode: String) -> PassphraseLanguage {
        let code = appLanguageCode.isEmpty
            ? (Locale.preferredLanguages.first.flatMap { Locale(identifier: $0).language.languageCode?.identifier } ?? "en")
            : appLanguageCode
        return PassphraseLanguage(rawValue: code) ?? .en
    }
}

struct PasswordGeneratorOptions: Codable, Equatable {
    var mode: PasswordMode = .random

    // .random / .numeric
    var length: Int = 16
    var includeUppercase = true
    var includeLowercase = true
    var includeDigits = true
    var specialLevel: SpecialCharsLevel = .simple

    // .passphrase
    var wordCount: Int = 4
    var capitalizeWords: Bool = true
    var includeNumber: Bool = true
    var separator: String = "-"
    var language: PassphraseLanguage = .en

    static let `default` = PasswordGeneratorOptions()
}

// MARK: - PasswordGenerator

struct PasswordGenerator {

    private static let lowercase     = Array("abcdefghijklmnopqrstuvwxyz")
    private static let uppercase     = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
    private static let digits        = Array("0123456789")
    // Common, broadly-accepted special characters — avoids brackets/quotes/pipe/backslash/caret
    // that some login forms (especially banking) silently reject or mis-escape. "Complex" is a
    // superset of "simple" plus the rest (feedback 2026-11-24: the original simple set still had
    // a couple of characters, like `$` and `%`, that users ran into rejections with).
    private static let specialsSimple  = Array("!?.@+-/=_")
    private static let specialsComplexExtra = Array("#$%^&*()[]{}|;:,<>~`\"'\\")
    private static let specialsComplex = specialsSimple + specialsComplexExtra

    /// Backwards-compatible default entry point — unchanged behavior for any caller that hasn't
    /// been updated to pass options (3–5 of each class, 14–19 chars total).
    static func generate() -> String {
        generate(options: .default)
    }

    static func generate(options: PasswordGeneratorOptions) -> String {
        switch options.mode {
        case .random:    return generateRandom(options: options)
        case .numeric:   return generateNumeric(length: options.length)
        case .passphrase: return generatePassphrase(options: options)
        }
    }

    // MARK: Random

    private static func generateRandom(options: PasswordGeneratorOptions) -> String {
        var pools: [[Character]] = []
        if options.includeLowercase { pools.append(lowercase) }
        if options.includeUppercase { pools.append(uppercase) }
        if options.includeDigits    { pools.append(digits) }
        switch options.specialLevel {
        case .none:    break
        case .simple:  pools.append(specialsSimple)
        case .complex: pools.append(specialsComplex)
        }
        // If every class got turned off, fall back to lowercase+digits so we never return "".
        if pools.isEmpty { pools = [lowercase, digits] }

        let length = max(options.length, pools.count)

        // Guarantee at least one character from each selected class, then fill the rest from the
        // combined pool, then shuffle — keeps the "at least one of each" property real generators
        // promise without biasing position.
        var chars: [Character] = pools.map { $0.randomElement()! }
        let combined = pools.flatMap { $0 }
        while chars.count < length {
            chars.append(combined.randomElement()!)
        }
        chars.shuffle()
        return String(chars)
    }

    // MARK: Numeric

    /// All-digits password — the format some banking/card sites still require instead of a
    /// normal alphanumeric password.
    private static func generateNumeric(length: Int) -> String {
        String((0..<max(length, 1)).map { _ in digits.randomElement()! })
    }

    // MARK: Passphrase

    private static func generatePassphrase(options: PasswordGeneratorOptions) -> String {
        let count = max(options.wordCount, 1)
        let pool = options.language.words
        var words = (0..<count).map { _ in pool.randomElement()! }
        if options.capitalizeWords {
            words = words.map { $0.prefix(1).uppercased() + $0.dropFirst() }
        }
        var parts = words
        if options.includeNumber {
            parts.append(String(Int.random(in: 0...99)))
        }
        return parts.joined(separator: options.separator)
    }
}
