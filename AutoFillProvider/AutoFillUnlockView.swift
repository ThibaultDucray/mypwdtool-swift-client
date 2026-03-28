import SwiftUI

/// Shown inside the AutoFill extension when the vault is locked.
struct AutoFillUnlockView: View {

    let onUnlock: () -> Void
    let onCancel: () -> Void

    @State private var password    = ""
    @State private var errorMsg: String?
    @FocusState private var focused: Bool

    var body: some View {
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
