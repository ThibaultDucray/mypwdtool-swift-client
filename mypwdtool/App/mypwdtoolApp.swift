import SwiftUI

@main
struct mypwdtoolApp: App {

    @ObservedObject private var mpManager = MasterPasswordManager.shared

    init() {
        do {
            try DatabaseManager.shared.open()
        } catch {
            print("DB open failed: \(error)")
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(mpManager)
        }
#if os(macOS)
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)
        .defaultSize(width: 920, height: 620)

#endif
#if os(macOS)
        Settings {
            SettingsView()
        }
#endif
    }
}

// MARK: - RootView

struct RootView: View {
    @EnvironmentObject private var mpManager: MasterPasswordManager

    var body: some View {
        Group {
            if mpManager.isUnlocked {
                EntryListView()
            } else {
                MasterPasswordView()
#if os(macOS)
                    .frame(minWidth: 400, minHeight: 500)
#endif
            }
        }
        .animation(.default, value: mpManager.isUnlocked)
#if os(iOS)
        .onReceive(
            NotificationCenter.default.publisher(for: UIScene.willDeactivateNotification)
        ) { _ in
            mpManager.checkAndLockIfExpired()
        }
#endif
    }
}
