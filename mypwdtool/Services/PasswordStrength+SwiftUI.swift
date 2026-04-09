import SwiftUI

extension PasswordStrength {
    var color: Color {
        switch self {
        case .veryWeak:   return .red
        case .weak:       return Color(red: 0.95, green: 0.45, blue: 0.0)
        case .fair:       return .yellow
        case .strong:     return .green
        case .veryStrong: return Color(red: 0.0, green: 0.7, blue: 0.4)
        }
    }
}
