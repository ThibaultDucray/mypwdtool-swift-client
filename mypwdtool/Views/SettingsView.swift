import SwiftUI
#if os(iOS)
import UIKit
#endif
#if os(macOS)
import AppKit
#endif

struct SettingsView: View {

    @ObservedObject private var mpManager = MasterPasswordManager.shared
    @ObservedObject private var syncManager = SyncManager.shared
    @Environment(\.dismiss) private var dismiss
    @AppStorage("appLanguage") private var appLanguage: String = ""

    @State private var biometricExpiryHours: Int = MasterPasswordManager.shared.biometricExpiryHours
    @State private var passwordExpiryDays: Int = MasterPasswordManager.shared.passwordExpiryDays
    @State private var showChangePassword = false
    @State private var errorMessage: String?
    @State private var successMessage: String?
    #if os(macOS)
    // Keyed by ChromeExtensionInstaller.Browser.rawValue rather than one @State per browser, so
    // adding Firefox later (the UI is laid out to make room for it — see browserExtensionSection)
    // is just adding a case to the Browser enum, not a new pair of @State vars + view code here.
    // Empty in `extensionCustomIDs` means "use the published ID" (see
    // ChromeExtensionInstaller.install's fallback), matching Kotlin's NativeHostInstaller UI.
    @State private var extensionCustomIDs: [String: String] = [:]
    @State private var extensionStatuses: [String: String] = [:]
    @State private var showExtensionAdvanced = false
    #endif

    private static let languages: [(code: String, label: String)] = [
        ("en", "English"),
        ("fr", "Français"),
        ("de", "Deutsch"),
        ("es", "Español"),
        ("it", "Italiano"),
        ("nl", "Nederlands"),
        ("pt", "Português"),
    ]

    private let expiryOptions = [1, 2, 4, 8, 12, 24, 48]
    private let passwordExpiryDayOptions = [1, 3, 7, 14, 30, 60, 90]

    private func expiryLabel(_ h: Int) -> LocalizedStringKey {
        h == 1 ? "1 hour" : "\(h) hours"
    }

    private func passwordExpiryDayLabel(_ d: Int) -> LocalizedStringKey {
        d == 1 ? "1 day" : "\(d) days"
    }

    var body: some View {
        NavigationStack {
            Form {

                Section {
                    Picker("Require master password every", selection: $passwordExpiryDays) {
                        ForEach(passwordExpiryDayOptions, id: \.self) { d in
                            Text(passwordExpiryDayLabel(d)).tag(d)
                        }
                    }
                    .onChange(of: passwordExpiryDays) { _, newValue in
                        mpManager.setPasswordExpiryDays(newValue)
                    }

                    if BiometricKeyStore.isAvailable {
                        Picker("Require \(mpManager.biometryType.localizedName) every", selection: $biometricExpiryHours) {
                            ForEach(expiryOptions, id: \.self) { h in
                                Text(expiryLabel(h)).tag(h)
                            }
                        }
                        .onChange(of: biometricExpiryHours) { _, newValue in
                            mpManager.setBiometricExpiryHours(newValue)
                        }
                    }

                    Button("Change master password") {
                        showChangePassword = true
                    }

                    Button(role: .destructive) {
                        mpManager.lock()
                        dismiss()
                    } label: {
                        Label("Lock vault", systemImage: "lock")
                    }
                } header: {
                    Text("Security")
                } footer: {
                    if BiometricKeyStore.isAvailable {
                        Text("Face ID/Touch ID can unlock the app between master-password prompts, but never later than the master password requirement above — once that period elapses, you must type the password again.")
                    }
                }

                Section("Language") {
                    Picker("Language", selection: $appLanguage) {
                        Text("System default").tag("")
                        ForEach(Self.languages, id: \.code) { lang in
                            Text(lang.label).tag(lang.code)
                        }
                    }
                }

                Section {
                    NavigationLink(destination: ActivityLogView()) {
                        Label("Activity Log", systemImage: "list.bullet.clipboard")
                    }
                    NavigationLink(destination: PasswordHealthView()) {
                        Label("Password Health", systemImage: "checkmark.shield")
                    }
                    NavigationLink(destination: DataProtectionView()) {
                        Label("How your data is protected", systemImage: "lock.shield")
                    }
                    NavigationLink(destination: SyncSettingsView()) {
                        Label("Sync", systemImage: syncManager.isConfigured ? "cloud.fill" : "cloud")
                    }
                }

                Section {
                    NavigationLink(destination: BackupView()) {
                        Label("Backup & Export", systemImage: "externaldrive")
                    }
                }

                #if os(iOS)
                // Added after feedback (2026-12) from a first-time user asking "will it fill in by
                // itself?" — AutoFill and the Safari extension both need a one-time manual enable
                // in iOS Settings that nothing in the app itself pointed to.
                Section {
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        Label("Open iOS Settings", systemImage: "gearshape")
                    }
                } header: {
                    Text("AutoFill & Safari extension")
                } footer: {
                    Text("To have MyPwdTool fill passwords for you, turn it on once in Settings → General → AutoFill & Passwords → Password Options, and also enable the MyPwdTool extension in Settings → Apps → Safari → Extensions.")
                }
                #endif

                #if os(macOS)
                // Mirrors the iOS AutoFill section above (2026-12) — macOS has its own
                // Password AutoFill provider extension (AutoFillProviderMac), which needs the
                // same one-time manual enable, this time in System Settings → Passwords.
                Section {
                    Button {
                        if let url = URL(string: "x-apple.systempreferences:") {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        Label("Open System Settings", systemImage: "gearshape")
                    }
                } header: {
                    Text("AutoFill")
                } footer: {
                    Text("To have MyPwdTool fill passwords for you, turn it on once in System Settings → Passwords → Password Options (or System Preferences → Passwords on older macOS).")
                }

                Section {
                    if ChromeExtensionInstaller.isHostBinaryBundled {
                        browserExtensionSection
                    } else {
                        // See ChromeExtensionInstaller.swift — the host binary isn't embedded in
                        // this build yet (needs a Copy Files build phase + target dependency
                        // added via Xcode, not something safe to hand-edit into project.pbxproj).
                        Text("Chrome extension setup isn't available in this build yet.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                } header: {
                    Text("Chrome / Edge Extension (macOS)")
                } footer: {
                    Text("Install MyPwdTool from the Chrome Web Store or Edge Add-ons, then click the matching Register button. Use \"Open extensions page…\" to pin or enable it afterward — Chrome and Edge jump straight to their extensions list; Firefox opens to its ≡ menu → Add-ons and themes, and Safari to Safari → Settings → Extensions.")
                }
                #endif

                Section("About") {
                    HStack {
                        Spacer()
                        VStack(spacing: 6) {
                            Image("Logo")
                                .resizable()
                                .scaledToFit()
                                .frame(width: 56, height: 56)
                            Text("MyPwdTool").font(.headline)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 8)
                    LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")
                    LabeledContent("Encryption", value: "AES-256-GCM (DEK + KEK)")
                    LabeledContent("Key derivation", value: "PBKDF2-SHA256 · 400k iter.")
                    LabeledContent("Associated data", value: "vault - entry - field")
                    LabeledContent("Storage", value: "SQLite (local)")
                    Link(destination: URL(string: "https://mypwdtool.com/")!) {
                        Label("Help", systemImage: "questionmark.circle")
                    }
                }

                if let msg = successMessage {
                    Section {
                        Text(msg).foregroundColor(.green)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Settings")
#if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
#endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .sheet(isPresented: $showChangePassword) {
                ChangeMasterPasswordView { result in
                    switch result {
                    case .success:
                        successMessage = String(localized: "Password changed successfully")
                    case .failure(let error):
                        errorMessage = error.localizedDescription
                    }
                }
            }
            .alert("Error", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK") { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    #if os(macOS)
    /// Register buttons side by side, one shared "Advanced" toggle, statuses grouped right below
    /// the buttons — laid out over `ChromeExtensionInstaller.Browser.allCases` so a future
    /// Firefox case (once the installer side supports it) needs no changes here, just one more
    /// button/status/field falling out of the same loops. Concise by default: a standard user
    /// sees two buttons and nothing else until they actually need a custom ID.
    private var browserExtensionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ForEach(ChromeExtensionInstaller.Browser.allCases, id: \.self) { browser in
                    Button("Register \(browser.displayName)") { register(browser) }
                }
            }
            ForEach(ChromeExtensionInstaller.Browser.allCases, id: \.self) { browser in
                if let status = extensionStatuses[browser.rawValue] {
                    Text("\(browser.displayName): \(status)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            // A user who's already registered the native host still has to find the browser's
            // own extensions page to actually enable/pin it — worth a direct shortcut rather than
            // making them hunt for it, per explicit direction (2026-12).
            Menu("Open extensions page…") {
                ForEach(ChromeExtensionInstaller.Browser.allCases, id: \.self) { browser in
                    Button(browser.displayName) { openExtensionsPage(browser) }
                }
                Button("Safari") { openSafariExtensionsPage() }
            }
            .font(.caption)
            Button(showExtensionAdvanced ? "Hide advanced" : "Advanced: use a different extension ID") {
                showExtensionAdvanced.toggle()
            }
            .font(.caption)
            if showExtensionAdvanced {
                Text("Only needed for a locally loaded unpacked build (Developer mode) — its ID differs from the published one. Leave empty to use the published ID.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                ForEach(ChromeExtensionInstaller.Browser.allCases, id: \.self) { browser in
                    TextField("\(browser.displayName) extension ID", text: customIDBinding(browser))
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                }
            }
        }
    }

    private func customIDBinding(_ browser: ChromeExtensionInstaller.Browser) -> Binding<String> {
        Binding(
            get: { extensionCustomIDs[browser.rawValue] ?? "" },
            set: { extensionCustomIDs[browser.rawValue] = $0 }
        )
    }

    private func register(_ browser: ChromeExtensionInstaller.Browser) {
        let customID = extensionCustomIDs[browser.rawValue] ?? ""
        let id = customID.isEmpty ? nil : customID
        switch ChromeExtensionInstaller.install(browser, extensionID: id) {
        case .success:
            extensionStatuses[browser.rawValue] = String(localized: "Registered.")
        case .failure(let error):
            extensionStatuses[browser.rawValue] = String(localized: "Failed: \(error.localizedDescription)")
        }
    }

    /// Each Chromium-family browser registers its own internal extensions-page scheme — opening
    /// it directly works as long as that browser is installed, no AppleScript or bundle-ID
    /// guessing needed.
    private func openExtensionsPage(_ browser: ChromeExtensionInstaller.Browser) {
        switch browser {
        case .chrome:
            // Registers itself as the external handler for its own internal-page scheme, so
            // opening it directly (same trick 1Password etc. use) jumps straight to the
            // extensions list instead of just launching the browser.
            if let url = URL(string: "chrome://extensions/") { NSWorkspace.shared.open(url) }
        case .edge:
            // "microsoft-edge:" (not "edge://") is Edge's own documented external URI scheme,
            // the same one Windows uses for jump lists/pinned tiles — more reliable than guessing
            // at an unregistered "edge://" scheme.
            if let url = URL(string: "microsoft-edge:extensions") { NSWorkspace.shared.open(url) }
        case .firefox:
            // Firefox's "about:addons" is an internal-only page with no externally-registered
            // scheme — opening it from outside the browser would silently do nothing. Just bring
            // Firefox to the front; the footer text below points the user to the right menu.
            NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/Firefox.app"))
        }
    }

    /// Safari has no equivalent internal-scheme deep link to its Extensions pane — just bring
    /// Safari to the front; the footer text below points the user to Settings → Extensions.
    private func openSafariExtensionsPage() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/Safari.app"))
    }
    #endif
}

// MARK: - ChangeMasterPasswordView

struct ChangeMasterPasswordView: View {
    let onResult: (Result<Void, Error>) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var currentPassword: String = ""
    @State private var newPassword: String = ""
    @State private var confirmPassword: String = ""
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            FieldForm {
                FieldSection {
                    fieldRow("Current password") {
                        SecureField("", text: $currentPassword)
                    }
                }
                FieldSection {
                    fieldRow("New password") {
                        SecureField("", text: $newPassword)
                    }
                    fieldRow("Confirm new password") {
                        SecureField("", text: $confirmPassword)
                    }
                } footer: {
                    Text("Only the encryption key (KEK) is recalculated. Data remains unchanged.")
                        .font(.caption)
                }
                if let err = errorMessage {
                    FieldSection {
                        Text(err).foregroundColor(.red).font(.caption)
                    }
                }
            }
            .navigationTitle("Change Password")
#if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
#endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Confirm") { submit() }
                        .disabled(currentPassword.isEmpty || newPassword.isEmpty || isLoading)
                }
            }
        }
    }

    private func submit() {
        guard newPassword == confirmPassword else {
            errorMessage = String(localized: "New passwords do not match")
            return
        }
        guard newPassword.count >= 8 else {
            errorMessage = String(localized: "New password must be at least 8 characters")
            return
        }
        isLoading = true
        errorMessage = nil
        Task {
            do {
                try MasterPasswordManager.shared.changeMasterPassword(
                    current: currentPassword,
                    new: newPassword
                )
                onResult(.success(()))
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
            isLoading = false
        }
    }
}
