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
            if !mpManager.isUnlocked {
                MasterPasswordView()
                    #if os(macOS)
                    .frame(minWidth: 400, minHeight: 500)
                    #endif
            } else {
                EntryListView()
            }
        }
        .animation(.default, value: mpManager.isUnlocked)
        .onChange(of: scenePhase) { _, newPhase in
            if case .active = newPhase {
                if !db.isOpen { db.openSavedVault() }
            } else {
                mpManager.checkAndLockIfExpired()
            }
        }
        #if os(iOS)
        .onReceive(
            NotificationCenter.default.publisher(for: UIScene.willDeactivateNotification)
        ) { _ in
            mpManager.checkAndLockIfExpired()
        }
        #endif
    }
}
