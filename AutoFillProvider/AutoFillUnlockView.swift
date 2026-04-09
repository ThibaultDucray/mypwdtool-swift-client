import SwiftUI

/// Shown inside the AutoFill extension when the vault is locked.
struct AutoFillUnlockView: View {

    let onUnlock: () -> Void
    let onCancel: () -> Void

    @State private var password      = ""
    @State private var errorMsg: String?
    @State private var isBioLoading  = false
    @FocusState private var focused: Bool

    private var showBiometric: Bool {
        MasterPasswordManager.shared.canUnlockWithBiometrics
    }

    var body: some View {
        #if os(macOS)
        macOSBody
        #else
        iOSBody
        #endif
    }

    // MARK: - macOS
    // Plain VStack — no NavigationStack. Popup is sized via preferredContentSize
    // in CredentialProviderViewController (300 × 360 pt).

    #if os(macOS)
    private var macOSBody: some View {
        VStack(spacing: 16) {
            // ── Header ──────────────────────────────────────────────────
            HStack {
                Button("Cancel", action: onCancel)
                    .buttonStyle(.plain)
                    .foregroundColor(.accentColor)
                    .keyboardShortcut(.escape, modifiers: [])
                Spacer()
            }

            Divider()

            // ── Logo + title ─────────────────────────────────────────────
            VStack(spacing: 8) {
                Image("Logo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 52, height: 52)

                Text("My Pwd Tool")
                    .font(.headline)
            }

            // ── Biometric button ─────────────────────────────────────────
            if showBiometric {
                let mpManager = MasterPasswordManager.shared
                Button(action: { Task { await triggerBiometricAsync() } }) {
                    Label(
                        isBioLoading
                            ? "Vérification…"
                            : "Unlock with \(mpManager.biometryType.localizedName)",
                        systemImage: mpManager.biometryType.systemImageName
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isBioLoading)

                HStack {
                    VStack { Divider() }
                    Text("or").font(.caption).foregroundColor(.secondary)
                    VStack { Divider() }
                }
            }

            // ── Password field ───────────────────────────────────────────
            VStack(alignment: .leading, spacing: 4) {
                SecureField("Master password", text: $password)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .onSubmit(unlock)

                if let err = errorMsg {
                    Text(err)
                        .font(.caption)
                        .foregroundColor(.red)
                }
            }

            // ── Action buttons ───────────────────────────────────────────
            HStack {
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.escape, modifiers: [])
                Spacer()
                Button("action.autofill.unlock", action: unlock)
                    .buttonStyle(.borderedProminent)
                    .disabled(password.isEmpty)
                    .keyboardShortcut(.return, modifiers: [])
            }
        }
        .padding(20)
        .task {
            if showBiometric {
                try? await Task.sleep(for: .milliseconds(300))
                await triggerBiometricAsync()
            } else {
                focused = true
            }
        }
    }
    #endif

    // MARK: - iOS

    #if os(iOS)
    private var iOSBody: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Spacer()

                Image("Logo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 72, height: 72)

                Text("My Pwd Tool")
                    .font(.title2.bold())

                // ── Biometric button ─────────────────────────────────────
                if showBiometric {
                    let mpManager = MasterPasswordManager.shared
                    Button(action: { Task { await triggerBiometricAsync() } }) {
                        Label(
                            isBioLoading
                                ? "Vérification…"
                                : "Unlock with \(mpManager.biometryType.localizedName)",
                            systemImage: mpManager.biometryType.systemImageName
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(isBioLoading)
                    .padding(.horizontal, 32)

                    HStack {
                        VStack { Divider() }
                        Text("or").font(.caption).foregroundColor(.secondary)
                        VStack { Divider() }
                    }
                    .padding(.horizontal, 32)
                }

                VStack(spacing: 8) {
                    SecureField("Master password", text: $password)
                        .textFieldStyle(.roundedBorder)
                        .focused($focused)
                        .onSubmit(unlock)

                    if let err = errorMsg {
                        Text(err)
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                }
                .padding(.horizontal, 32)

                Group {
                    if showBiometric {
                        Button("action.autofill.unlock", action: unlock)
                            .buttonStyle(.bordered)
                    } else {
                        Button("action.autofill.unlock", action: unlock)
                            .buttonStyle(.borderedProminent)
                    }
                }
                .controlSize(.large)
                .disabled(password.isEmpty)

                Spacer()
            }
            .task {
                if showBiometric {
                    try? await Task.sleep(for: .milliseconds(300))
                    await triggerBiometricAsync()
                } else {
                    focused = true
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
            }
        }
    }
    #endif

    // MARK: - Logic

    @MainActor
    private func triggerBiometricAsync() async {
        guard !isBioLoading else { return }
        isBioLoading = true
        let ok = await MasterPasswordManager.shared.unlockWithBiometrics()
        isBioLoading = false
        if ok { onUnlock() }
    }

    private func unlock() {
        errorMsg = nil
        do {
            let ok = try MasterPasswordManager.shared.unlock(password: password)
            if ok { onUnlock() } else { errorMsg = String(localized: "Incorrect password") }
        } catch {
            errorMsg = error.localizedDescription
        }
    }
}
