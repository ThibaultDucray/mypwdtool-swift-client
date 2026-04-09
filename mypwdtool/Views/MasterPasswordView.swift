import SwiftUI
import LocalAuthentication

// MARK: - MasterPasswordView
// Shown on launch when vault is locked, or when setting up for the first time.

struct MasterPasswordView: View {

    @ObservedObject private var mpManager = MasterPasswordManager.shared

    @State private var password        = ""
    @State private var confirmPassword = ""
    @State private var errorMessage:   String?
    @State private var isLoading       = false
    @State private var isBioLoading    = false

    private var isFirstSetup: Bool { !mpManager.hasMasterPassword }
    private var showBiometric: Bool {
        !isFirstSetup && mpManager.canUnlockWithBiometrics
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

            Text(isFirstSetup
                 ? "Choose a master password. It will never be stored."
                 : "Enter your master password to access your data.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)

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
                SecureField("Master password", text: $password)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(submit)

                if isFirstSetup {
                    SecureField("Confirm password", text: $confirmPassword)
                        .textFieldStyle(.roundedBorder)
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
                            Text(isFirstSetup ? "Create vault" : "action.autofill.unlock")
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button(action: submit) {
                        if isLoading {
                            ProgressView()
                        } else {
                            Text(isFirstSetup ? "Create vault" : "action.autofill.unlock")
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
        // Auto-trigger biometrics on appear (after a short delay so the view settles).
        // On cancel/failure the user sees the password field ready to type.
        .task {
            if showBiometric {
                try? await Task.sleep(for: .milliseconds(400))
                await triggerBiometricAsync()
            }
        }
    }

    // MARK: - Biometric

    private func triggerBiometric() {
        Task { await triggerBiometricAsync() }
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
