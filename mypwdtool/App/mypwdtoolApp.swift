import SwiftUI

extension Notification.Name {
    static let newEntryRequested     = Notification.Name("newEntryRequested")
    static let manageVaultsRequested = Notification.Name("manageVaultsRequested")
    static let settingsRequested     = Notification.Name("settingsRequested")
    static let entryTransferCompleted = Notification.Name("entryTransferCompleted")
}

// MARK: - Commands

/// Website links need to land on the right localized page — the site mirrors the app's own
/// "appLanguage" setting (empty = follow system) at `mypwdtool.com/<lang>/...`, with English
/// (the default content language) living at the bare root instead of `/en/...`.
enum WebsiteLink {
    static let supportedLanguageCodes: Set<String> = ["en", "fr", "de", "es", "it", "nl", "pt"]

    static func url(path: String, appLanguage: String) -> URL {
        let systemCode = Locale.current.language.languageCode?.identifier ?? "en"
        let code = appLanguage.isEmpty ? systemCode : appLanguage
        let lang = supportedLanguageCodes.contains(code) ? code : "en"
        let prefix = lang == "en" ? "" : "\(lang)/"
        return URL(string: "https://mypwdtool.com/\(prefix)\(path)")!
    }
}

struct AppCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @AppStorage("appLanguage") private var appLanguage: String = ""

    var body: some Commands {
        // MARK: File menu
        CommandGroup(replacing: .newItem) {
            Button("New Entry") {
                NotificationCenter.default.post(name: .newEntryRequested, object: nil)
            }
            .keyboardShortcut("n")
        }

        CommandGroup(after: .newItem) {
            Button("Manage Vaults…") {
                NotificationCenter.default.post(name: .manageVaultsRequested, object: nil)
            }
            Divider()
            Button("Lock Vault") {
                MasterPasswordManager.shared.lock()
            }
            .keyboardShortcut("l", modifiers: [.command, .shift])
        }

        // MARK: App menu — Settings (opens sheet, not native window)
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") {
                NotificationCenter.default.post(name: .settingsRequested, object: nil)
            }
            .keyboardShortcut(",", modifiers: .command)
        }

        // MARK: Window menu — reopen after closing
        CommandGroup(after: .windowArrangement) {
            Button("New Window") {
                openWindow(id: "main")
            }
            .keyboardShortcut("n", modifiers: [.command, .option])
        }

        // MARK: Help menu — SwiftUI's default entry tries to open a nonexistent AppleHelp
        // book (no CFBundleHelpBookName/Folder is set), which shows an error. Point it at the
        // website instead. Two entries per explicit direction (2026-12): the site itself, and
        // the "how to use the app" guide, both honoring the app's language setting.
        #if os(macOS)
        CommandGroup(replacing: .help) {
            Button("MyPwdTool Website") {
                NSWorkspace.shared.open(WebsiteLink.url(path: "", appLanguage: appLanguage))
            }
            Button("Using MyPwdTool") {
                NSWorkspace.shared.open(WebsiteLink.url(path: "using-mypwdtool/", appLanguage: appLanguage))
            }
        }
        #endif
    }
}

#if os(macOS)
/// Closing the last window would otherwise quit the app (SwiftUI's default) — password managers
/// conventionally hide to a menu-bar icon instead, per explicit direction (2026-07-24), matching
/// the same behavior implemented on the Kotlin/Windows client's system tray. `MenuBarExtra`
/// below is what actually reopens the window; "Quit" there is the only way to really exit.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
#endif

@main
struct mypwdtoolApp: App {

    #if os(macOS)
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openMenuBarWindow
    #endif

    @ObservedObject private var mpManager = MasterPasswordManager.shared
    @ObservedObject private var db        = DatabaseManager.shared
    @ObservedObject private var vaultRegistry = VaultRegistry.shared
    @AppStorage("appLanguage") private var appLanguage: String = ""

    // Changing this ID forces SwiftUI to destroy and recreate the entire view
    // tree, which makes all Text("Key") views re-resolve their localized strings
    // after AppleLanguages has been updated in UserDefaults.
    @State private var refreshKey = UUID()

    init() {
        // Apply stored language BEFORE the first view render so the bundle
        // returns the right lproj from the very first draw.
        Self.applyLanguage(UserDefaults.standard.string(forKey: "appLanguage") ?? "")
        // Register existing vault.mpt as "Personal" on first launch
        VaultRegistry.shared.migrateDefaultVaultIfNeeded()
        DatabaseManager.shared.openSavedVault()
        // Lets the Safari extension (and the Chrome native-messaging host) ask this process to
        // briefly release the vault so it can write a new/updated password — see
        // VaultAccessCoordinator.swift. Harmless no-op until something actually requests it.
        DatabaseManager.shared.startObservingVaultAccessRequests()
        #if os(macOS)
        // The Chrome extension's native host (MyPwdToolChromeHost) is macOS-only.
        ChromeHostSocketListener.shared.start()
        #endif
        // StoreManager.shared is otherwise a lazy singleton, first touched only when the user
        // opens Settings → Sync or the paywall — which means its Transaction.updates listener
        // (renewals, refunds, revocations) wouldn't start until then either. Touching it here
        // guarantees the listener runs for the whole app session, not just after the user
        // happens to visit one of those screens.
        _ = StoreManager.shared
    }

    // Sets the language the bundle uses for all localizedString(forKey:) lookups.
    // Empty code → remove override, fall back to the system preferred languages.
    static func applyLanguage(_ code: String) {
        if code.isEmpty {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        } else {
            UserDefaults.standard.set([code, "en"], forKey: "AppleLanguages")
        }
    }

    private var locale: Locale {
        appLanguage.isEmpty ? .current : Locale(identifier: appLanguage)
    }

    var body: some Scene {
        WindowGroup(id: "main") {
            RootView()
                .id(refreshKey)               // recreate tree on language change
                .environmentObject(mpManager)
                .environmentObject(db)
                .environmentObject(vaultRegistry)
                .environment(\.locale, locale) // keeps date/number formatting in sync
                .onChange(of: appLanguage) { _, newCode in
                    Self.applyLanguage(newCode)
                    refreshKey = UUID()        // trigger full view tree recreation
                }
        }
        .commands { AppCommands() }

        #if os(macOS)
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)
        #endif

        #if os(macOS)
        // A raw full-color asset image forced into an 18pt menu-bar frame doesn't reliably
        // render there — an SF Symbol renders as a proper monochrome/template icon for free
        // (adapts to light/dark menu bar, matches every other menu-bar-extra app) and also lets
        // the icon itself reflect lock state, per explicit direction (2026-07-24): a filled
        // shield+open-lock while unlocked, a plain closed lock once locked.
        MenuBarExtra(
            "MyPwdTool",
            systemImage: mpManager.isUnlocked ? "lock.shield.fill" : "lock.fill"
        ) {
            Button("Show MyPwdTool") { openMenuBarWindow(id: "main") }
            Divider()
            Button("Quit") { NSApplication.shared.terminate(nil) }
        }
        #endif
    }
}

// MARK: - RootView

struct RootView: View {
    @EnvironmentObject private var mpManager: MasterPasswordManager
    @EnvironmentObject private var db: DatabaseManager
    @EnvironmentObject private var vaultRegistry: VaultRegistry
    @Environment(\.scenePhase) private var scenePhase
    // Versioned (not a plain Bool) so an app update re-prompts automatically — matches the
    // Kotlin clients' own acceptedTermsVersion gate (added 2026-09-08): terms may have changed
    // between versions, so acceptance under an older version shouldn't silently carry forward.
    @AppStorage("acceptedTermsVersion") private var acceptedTermsVersion: String = ""

    private var currentAppVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }

    var body: some View {
        Group {
            if acceptedTermsVersion != currentAppVersion {
                TermsAcceptanceView()
            } else if !mpManager.isUnlocked {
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
            switch newPhase {
            case .active:
                if !db.isOpen { db.openSavedVault() }
                SecurityEventLogger.shared.flushPendingEvents()
                SyncManager.shared.resumeIfNeeded()
                BinPurger.purgeExpiredEntries()
            case .background:
                mpManager.checkAndLockIfExpired()
                #if os(iOS)
                SyncManager.shared.stopEngine()
                db.close()
                #endif
            default:
                break
            }
        }
        .onChange(of: vaultRegistry.activeVaultID) { _, _ in
            switchVault()
        }
    }

    private func switchVault() {
        SyncManager.shared.stopEngine()
        mpManager.vaultDidChange()   // locks vault, clears DEK
        guard let vault = vaultRegistry.activeVault else { return }
        db.openVault(at: vault.url)
        // mpManager is now locked — RootView shows MasterPasswordView automatically
    }
}
