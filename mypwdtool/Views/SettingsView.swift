import SwiftUI

struct SettingsView: View {

    @ObservedObject private var mpManager = MasterPasswordManager.shared
    @Environment(\.dismiss) private var dismiss
    @AppStorage("appLanguage") private var appLanguage: String = ""

    @State private var biometricExpiryHours: Int = MasterPasswordManager.shared.biometricExpiryHours
    @State private var passwordExpiryDays: Int = MasterPasswordManager.shared.passwordExpiryDays
    @State private var showChangePassword = false
    @State private var errorMessage: String?
    @State private var successMessage: String?
    #if os(macOS)
    @State private var chromeExtensionID = ChromeExtensionInstaller.publishedExtensionID
    @State private var chromeExtensionStatus: String?
    @State private var showChromeExtensionAdvanced = false
    #endif

    private static let languages: [(code: String, label: String)] = [
        ("en", "English"),
        ("fr", "Français"),
        ("de", "Deutsch"),
        ("es", "Español"),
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
                        Label("Sync", systemImage: "arrow.triangle.2.circlepath")
                    }
                }

                Section {
                    NavigationLink(destination: BackupView()) {
                        Label("Backup & Export", systemImage: "externaldrive")
                    }
                }

                #if os(macOS)
                Section {
                    if ChromeExtensionInstaller.isHostBinaryBundled {
                        Button("Register") {
                            switch ChromeExtensionInstaller.install(extensionID: chromeExtensionID) {
                            case .success:
                                chromeExtensionStatus = String(localized: "Registered.")
                            case .failure(let error):
                                chromeExtensionStatus = String(localized: "Failed: \(error.localizedDescription)")
                            }
                        }
                        if let status = chromeExtensionStatus {
                            Text(status).font(.caption).foregroundColor(.secondary)
                        }
                        Text("ID: \(chromeExtensionID)")
                            .font(.caption2)
                            .foregroundColor(.secondary.opacity(0.6))
                        Button(showChromeExtensionAdvanced ? "Hide advanced" : "Advanced: use a different extension ID") {
                            showChromeExtensionAdvanced.toggle()
                        }
                        .font(.caption)
                        if showChromeExtensionAdvanced {
                            Text("Only needed for a locally loaded unpacked build (chrome://extensions, Developer mode) — its ID differs from the published one.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            TextField("Extension ID", text: $chromeExtensionID)
                                .textFieldStyle(.roundedBorder)
                                .autocorrectionDisabled()
                        }
                    } else {
                        // See ChromeExtensionInstaller.swift — the host binary isn't embedded in
                        // this build yet (needs a Copy Files build phase + target dependency
                        // added via Xcode, not something safe to hand-edit into project.pbxproj).
                        Text("Chrome extension setup isn't available in this build yet.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                } header: {
                    Text("Chrome Extension (macOS)")
                } footer: {
                    Text("Install MyPwdTool from the Chrome Web Store, then click Register.")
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
                    Link(destination: URL(string: "https://tducray.fr/mypwdtool/")!) {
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
