import SwiftUI

// MARK: - MasterPasswordView
// Shown on launch when vault is locked, or when setting up for the first time.

struct MasterPasswordView: View {

    @ObservedObject private var mpManager = MasterPasswordManager.shared

    @State private var password: String = ""
    @State private var confirmPassword: String = ""
    @State private var errorMessage: String?
    @State private var isLoading: Bool = false

    private var isFirstSetup: Bool { !mpManager.hasMasterPassword }

    var body: some View {
        VStack(spacing: 28) {
            Spacer()

            // Icon
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 64))
                .foregroundColor(.accentColor)

            Text(isFirstSetup ? "Créer votre vault" : "Déverrouiller le vault")
                .font(.title2.bold())

            Text(isFirstSetup
                 ? "Choisissez un mot de passe maître. Il ne sera jamais stocké."
                 : "Entrez votre mot de passe maître pour accéder à vos données.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)

            // Password fields
            VStack(spacing: 12) {
                SecureField("Mot de passe maître", text: $password)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { submit() }

                if isFirstSetup {
                    SecureField("Confirmer le mot de passe", text: $confirmPassword)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { submit() }
                }
            }
            .padding(.horizontal, 40)

            if let err = errorMessage {
                Text(err)
                    .foregroundColor(.red)
                    .font(.caption)
            }

            Button(action: submit) {
                if isLoading {
                    ProgressView()
                } else {
                    Text(isFirstSetup ? "Créer le vault" : "Déverrouiller")
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(password.isEmpty || isLoading)
            .padding(.horizontal, 40)

            Spacer()
        }
        .frame(maxWidth: 400)
        .padding()
    }

    private func submit() {
        errorMessage = nil
        guard !password.isEmpty else { return }

        if isFirstSetup {
            guard password == confirmPassword else {
                errorMessage = "Les mots de passe ne correspondent pas"
                return
            }
            guard password.count >= 8 else {
                errorMessage = "Le mot de passe doit faire au moins 8 caractères"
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
                    if !ok { errorMessage = "Mot de passe incorrect" }
                }
            } catch {
                errorMessage = error.localizedDescription
            }
            isLoading = false
        }
    }
}
