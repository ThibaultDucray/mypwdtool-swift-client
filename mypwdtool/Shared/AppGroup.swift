import Foundation

/// Shared App Group container used by both the main app and the AutoFill extension.
/// The identifier must match the App Groups entitlement on both targets.
enum AppGroup {
    static let suiteName = "group.com.thibaultducray.mypwdtool"

    static var defaults: UserDefaults {
        UserDefaults(suiteName: suiteName) ?? .standard
    }
}
