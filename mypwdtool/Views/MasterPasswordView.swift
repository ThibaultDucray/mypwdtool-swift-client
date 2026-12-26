import SwiftUI
import LocalAuthentication
#if os(macOS)
import AppKit
#endif

// MARK: - MasterPasswordView
// Shown on launch when vault is locked, or when setting up for the first time.

struct MasterPasswordView: View {

    @ObservedObject private var mpManager = MasterPasswordManager.shared
    // Observing these too (not just mpManager) is required, not cosmetic: `showBiometric`
    // depends on `DatabaseManager.shared.vaultID`, which is only valid while the DB is open.
    // On iOS the DB closes when the app backgrounds and silently reopens on foreground —
    // without observing `db` here, that reopen never triggers a re-render of this view, so
    // the biometric button/button stayed stuck hidden until some unrelated @State change
    // (e.g. typing into the password field) happened to force SwiftUI to recompute it fresh.
    @EnvironmentObject private var db: DatabaseManager
    @EnvironmentObject private var vaultRegistry: VaultRegistry

    @State private var password        = ""
    @State private var confirmPassword = ""
    @State private var showPassword        = false
    @State private var showConfirmPassword = false
    @State private var errorMessage:   String?
    @State private var isLoading       = false
    @State private var isBioLoading    = false
    @State private var showVaultPicker = false
    // Guards the auto-biometric-on-appear/on-activate flow so it fires at most once per lock
    // cycle — without it, repeatedly activating/deactivating the window (e.g. clicking away and
    // back while typing) would re-pop the system prompt every time.
    @State private var didAutoTriggerBiometric = false

    private var isFirstSetup: Bool { !mpManager.hasMasterPassword }
    private var showBiometric: Bool {
        !isFirstSetup && mpManager.canUnlockWithBiometrics
    }

    /// Explains the two independent reprompt timers (Settings → Security) so a locked-out
    /// user understands why they're being asked for the password specifically, rather than
    /// just biometrics — mirrors the wording in SettingsView's footer.
    private var repromptPolicyExplanation: String {
        let days = mpManager.passwordExpiryDays
        let dayPart = days == 1
            ? String(localized: "Master password is required every day.")
            : String(localized: "Master password is required every \(days) days.")
        guard BiometricKeyStore.isAvailable else { return dayPart }
        let hours = mpManager.biometricExpiryHours
        let bioName = mpManager.biometryType.localizedName
        let hourPart = hours == 1
            ? String(localized: "\(bioName) is accepted every hour in between.")
            : String(localized: "\(bioName) is accepted every \(hours) hours in between.")
        return dayPart + " " + hourPart
    }

    var body: some View {
        VStack(spacing: 28) {
            Spacer()

            Image("Logo")
                .resizable()
                .scaledToFit()
                .frame(width: 128, height: 128)

            Text(isFirstSetup ? "Create your vault" : "Unlock vault")
                .font(.title2.bold())

            // Vaults can have different master passwords, so on a locked screen it's worth
            // being explicit about which one is being unlocked here.
            if !isFirstSetup, let vaultName = vaultRegistry.activeVault?.name {
                // Reported live (2026-08-05): no way to switch vaults from the lock screen —
                // previously the only path was unlocking the wrong vault first, then using
                // Settings › Manage Vaults. RootView already reacts to vaultRegistry.activeVaultID
                // changing (locks + opens the new vault's DB, leaving this screen showing for it),
                // so activateVault(_:) alone is enough.
                //
                // Always shown, not just when a second vault already exists (2026-08-10 follow-up)
                // — a device with only one vault previously had no way in at all here, which is
                // exactly the case that matters most: forgetting that one vault's master password
                // left no escape hatch except reinstalling. LockedVaultPickerView's "Create a new
                // vault" option covers that; switching only matters once 2+ vaults exist.
                Button {
                    showVaultPicker = true
                } label: {
                    Label(vaultName, systemImage: "chevron.up.chevron.down")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.plain)
                .foregroundColor(.accentColor)
            }

            Text(isFirstSetup
                 ? "Choose a master password. It will never be stored."
                 : "Enter your master password to access your data.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)

            if isFirstSetup {
                Text("Choose this password carefully and don't lose it — it's never stored anywhere, so if you forget it, nobody, including us, can recover your vault.")
                    .font(.caption)
                    .foregroundColor(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }

            if !isFirstSetup {
                Text(repromptPolicyExplanation)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }

            // ── Biometric button ──────────────────────────────────────────
            if showBiometric {
                Button(action: triggerBiometric) {
                    Label(
                        isBioLoading
                            ? "Verifying…"
                            : "Unlock with \(mpManager.biometryType.localizedName)",
                        systemImage: mpManager.biometryType.systemImageName
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(isBioLoading || isLoading)
                .padding(.horizontal, 40)
            }

            // ── Password fields ───────────────────────────────────────────
            if showBiometric {
                HStack {
                    VStack { Divider() }
                    Text("or").font(.caption).foregroundColor(.secondary)
                    VStack { Divider() }
                }
                .padding(.horizontal, 40)
            }

            VStack(spacing: 12) {
                revealableField("Master password", text: $password, isRevealed: $showPassword)
                    .onSubmit(submit)

                if isFirstSetup {
                    revealableField("Confirm password", text: $confirmPassword, isRevealed: $showConfirmPassword)
                        .onSubmit(submit)
                }
            }
            .padding(.horizontal, 40)

            if let err = errorMessage {
                Text(err)
                    .foregroundColor(.red)
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
            }

            Group {
                if showBiometric {
                    Button(action: submit) {
                        if isLoading {
                            ProgressView()
                        } else {
                            Text(isFirstSetup ? "Create vault" : "Unlock")
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button(action: submit) {
                        if isLoading {
                            ProgressView()
                        } else {
                            Text(isFirstSetup ? "Create vault" : "Unlock")
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .controlSize(.large)
            .disabled(password.isEmpty || isLoading || isBioLoading)
            .padding(.horizontal, 40)

            Spacer()
        }
        .frame(maxWidth: 400)
        .padding()
        // Auto-trigger biometrics on appear (after a short delay so the view settles) — but only
        // while the app window is actually frontmost. Without this guard, the auto-lock timer
        // firing while the app sits open-but-inactive (working in another app, watching a movie,
        // screen-sharing) popped the system Touch ID sheet over whatever the user was actually
        // doing. Reported live 2026-09-08. On cancel/failure the user sees the password field
        // ready to type.
        .task {
            if showBiometric {
                try? await Task.sleep(for: .milliseconds(400))
                await triggerIfAppActive()
            }
        }
        #if os(macOS)
        // Covers the case the `.task` above skipped (app was inactive at lock time): fires once
        // the very next time the window is actually brought to the front, rather than never
        // prompting again until the app is relaunched.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await triggerIfAppActive() }
        }
        #endif
        .sheet(isPresented: $showVaultPicker) {
            LockedVaultPickerView()
        }
    }

    // MARK: - Reveal toggle

    @ViewBuilder
    private func revealableField(_ titleKey: LocalizedStringKey, text: Binding<String>, isRevealed: Binding<Bool>) -> some View {
        HStack {
            Group {
                if isRevealed.wrappedValue {
                    TextField(titleKey, text: text)
                } else {
                    SecureField(titleKey, text: text)
                }
            }
            .textFieldStyle(.roundedBorder)
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            #endif

            Button {
                isRevealed.wrappedValue.toggle()
            } label: {
                Image(systemName: isRevealed.wrappedValue ? "eye.slash" : "eye")
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Biometric

    private func triggerBiometric() {
        Task { await triggerBiometricAsync() }
    }

    @MainActor
    private func triggerIfAppActive() async {
        guard showBiometric, !didAutoTriggerBiometric, !isBioLoading else { return }
        #if os(macOS)
        guard NSApp.isActive else { return }
        #endif
        didAutoTriggerBiometric = true
        await triggerBiometricAsync()
    }

    @MainActor
    private func triggerBiometricAsync() async {
        guard !isBioLoading else { return }
        isBioLoading = true
        errorMessage = nil
        let ok = await mpManager.unlockWithBiometrics()
        isBioLoading = false
        if !ok {
            // Only show an error when the user explicitly tapped the button,
            // not on the automatic attempt (where silent fallback to password is fine).
        }
    }

    // MARK: - Password

    private func submit() {
        errorMessage = nil
        guard !password.isEmpty else { return }

        if isFirstSetup {
            guard password == confirmPassword else {
                errorMessage = String(localized: "Passwords do not match")
                return
            }
            guard password.count >= 8 else {
                errorMessage = String(localized: "Password must be at least 8 characters")
                return
            }
        }

        isLoading = true
        Task {
            do {
                if isFirstSetup {
                    try MasterPasswordManager.shared.setupMasterPassword(password)
                } else {
                    let ok = try MasterPasswordManager.shared.unlock(password: password)
                    if !ok { errorMessage = String(localized: "Incorrect password") }
                }
            } catch {
                errorMessage = error.localizedDescription
            }
            isLoading = false
        }
    }
}

// MARK: - LockedVaultPickerView

/// Minimal "switch vault" list reachable from the lock screen — deliberately not the full
/// VaultManagerView (rename/delete): a locked screen should let you pick which vault to unlock
/// or start a fresh one, not expose renaming/deleting, and doesn't need its master password
/// entered first. "Create a new vault" is the escape hatch for a device with only one vault
/// whose master password was forgotten — previously that case had no way in here at all, since
/// the picker itself only appeared once a second vault already existed (2026-08-10 follow-up).
private struct LockedVaultPickerView: View {
    @EnvironmentObject private var vaultRegistry: VaultRegistry
    @Environment(\.dismiss) private var dismiss
    @State private var showCreateVault = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(vaultRegistry.vaults) { vault in
                        Button {
                            vaultRegistry.activateVault(vault)
                            dismiss()
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(vault.name)
                                        .foregroundColor(.primary)
                                    Text(vault.filename)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                if vault.id == vaultRegistry.activeVaultID {
                                    Image(systemName: "checkmark")
                                        .foregroundColor(.accentColor)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                Section {
                    Button {
                        showCreateVault = true
                    } label: {
                        Label("Create a new vault…", systemImage: "plus.circle")
                    }
                }
            }
            .navigationTitle("Switch Vault")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .sheet(isPresented: $showCreateVault) {
                // VaultCreateView (VaultManagerView.swift) already activates the new vault and
                // dismisses itself on Create — that activateVault(_:) call is what makes RootView
                // switch to it, same mechanism as picking an existing vault above.
                VaultCreateView(onCreated: { dismiss() })
            }
        }
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 300)
        #endif
    }
}
