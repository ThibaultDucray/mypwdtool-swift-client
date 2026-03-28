import SwiftUI

@main
struct mypwdtoolApp: App {

    @ObservedObject private var mpManager = MasterPasswordManager.shared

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
    @Environment(\.scenePhase) private var scenePhase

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

        // ✅ Ouvre la DB au moment où l'app est déverrouillée (et la ferme quand verrouillée)
        // Utilise .task(id:) pour ne pas rerun en boucle à chaque redraw, seulement lors du changement isUnlocked.
        .task(id: mpManager.isUnlocked) {
            if mpManager.isUnlocked {
                do {
                    // ⚠️ openAsync : résout iCloud (potentiellement lent) hors main thread. [1](https://docs.developer.apple.com/tutorials/data/documentation/foundation/filemanager/url%28forubiquitycontaineridentifier:%29.md)[2](https://developer.apple.com/documentation/foundation/filemanager/url%28forubiquitycontaineridentifier:%29)
                    try await DatabaseManager.shared.openAsync()
                } catch {
                    print("DB openAsync failed: \(error)")
                    // Optionnel : si tu veux relocker en cas d'échec
                    // mpManager.lock()
                }
            } else {
                // Quand l'utilisateur verrouille, on ferme la DB.
                DatabaseManager.shared.close()
            }
        }

        // ✅ Gestion cycle de vie (iOS + macOS)
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .active:
                break
            case .inactive, .background:
                // iOS/macOS : si on quitte l'app, on check l'expiration et on lock si besoin
                mpManager.checkAndLockIfExpired()
                if !mpManager.isUnlocked {
                    DatabaseManager.shared.close()
                }
            @unknown default:
                break
            }
        }

        #if os(iOS)
        // Tu peux garder ton mécanisme iOS si tu y tiens.
        // (Avec scenePhase ci-dessus, c'est déjà bien couvert.)
        .onReceive(
            NotificationCenter.default.publisher(for: UIScene.willDeactivateNotification)
        ) { _ in
            mpManager.checkAndLockIfExpired()
            if !mpManager.isUnlocked {
                DatabaseManager.shared.close()
            }
        }
        #endif
    }
}

