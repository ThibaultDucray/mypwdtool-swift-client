import SwiftUI

extension Notification.Name {
    static let newEntryRequested = Notification.Name("newEntryRequested")
}

// MARK: - Commands

struct AppCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Nouvelle entrée") {
                NotificationCenter.default.post(name: .newEntryRequested, object: nil)
            }
            .keyboardShortcut("n")
        }
    }
}

@main
struct mypwdtoolApp: App {

    @ObservedObject private var mpManager = MasterPasswordManager.shared
    @ObservedObject private var db        = DatabaseManager.shared

    init() {
        // Open the saved vault synchronously on startup.
        // Fast: the file is already on disk (local or cloud-synced folder).
        DatabaseManager.shared.openSavedVault()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(mpManager)
                .environmentObject(db)
        }
        .commands { AppCommands() }

        #if os(macOS)
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)
        //.defaultSize(width: 920, height: 620)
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
    @EnvironmentObject private var db: DatabaseManager
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if !db.isOpen {
                // No vault configured yet (first launch) or vault file missing.
                VaultSetupView()
                    #if os(macOS)
                    .frame(minWidth: 480, minHeight: 400)
                    #endif
            } else if !mpManager.isUnlocked {
                MasterPasswordView()
                    #if os(macOS)
                    .frame(minWidth: 400, minHeight: 500)
                    #endif
            } else {
                EntryListView()
            }
        }
        .animation(.default, value: db.isOpen)
        .animation(.default, value: mpManager.isUnlocked)
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .inactive, .background:
                mpManager.checkAndLockIfExpired()
                if !mpManager.isUnlocked { db.close() }
            default: break
            }
        }
        #if os(iOS)
        .onReceive(
            NotificationCenter.default.publisher(for: UIScene.willDeactivateNotification)
        ) { _ in
            mpManager.checkAndLockIfExpired()
            if !mpManager.isUnlocked { db.close() }
        }
        #endif
    }
}
