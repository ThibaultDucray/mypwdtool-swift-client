import SwiftUI

/// Shown inside the AutoFill extension when the vault is locked.
struct AutoFillUnlockView: View {

    let onUnlock: () -> Void
    let onCancel: () -> Void

    @State private var password    = ""
    @State private var errorMsg: String?
    @FocusState private var focused: Bool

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
                Button("Annuler", action: onCancel)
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

            // ── Password field ───────────────────────────────────────────
            VStack(alignment: .leading, spacing: 4) {
                SecureField("Mot de passe maître", text: $password)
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
                Button("Annuler", action: onCancel)
                    .keyboardShortcut(.escape, modifiers: [])
                Spacer()
                Button("Déverrouiller", action: unlock)
                    .buttonStyle(.borderedProminent)
                    .disabled(password.isEmpty)
                    .keyboardShortcut(.return, modifiers: [])
            }
        }
        .padding(20)
        .onAppear { focused = true }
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

                VStack(spacing: 8) {
                    SecureField("Mot de passe maître", text: $password)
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

                Button("Déverrouiller", action: unlock)
                    .buttonStyle(.borderedProminent)
                    .disabled(password.isEmpty)

                Spacer()
            }
            .onAppear { focused = true }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler", action: onCancel)
                }
            }
        }
    }
    #endif

    // MARK: - Logic

    private func unlock() {
        errorMsg = nil
        do {
            let ok = try MasterPasswordManager.shared.unlock(password: password)
            if ok { onUnlock() } else { errorMsg = "Mot de passe incorrect" }
        } catch {
            errorMsg = error.localizedDescription
        }
    }
}
