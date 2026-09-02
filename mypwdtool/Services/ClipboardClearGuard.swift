import Foundation

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Schedules a delayed clipboard clear after a sensitive copy. Deliberately a standalone
/// singleton, not owned by any screen's view model — the whole point is that it must keep
/// running after the user navigates away (which is exactly when they're about to paste
/// what they copied), so its timer must not be tied to a view model's onDisappear/deinit.
@MainActor
final class ClipboardClearGuard {
    static let shared = ClipboardClearGuard()
    private init() {}

    private var timer: Timer?

    /// Clears the system clipboard ~45s after a copy, but only if it still holds what we put
    /// there (so we don't wipe something the user copied from elsewhere in the meantime).
    func scheduleClear(for text: String, after seconds: TimeInterval = 45) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in
            Task { @MainActor in
#if canImport(UIKit)
                if UIPasteboard.general.string == text { UIPasteboard.general.string = "" }
#elseif canImport(AppKit)
                if NSPasteboard.general.string(forType: .string) == text {
                    NSPasteboard.general.clearContents()
                }
#endif
            }
        }
    }
}
