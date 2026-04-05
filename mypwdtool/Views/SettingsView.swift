import SwiftUI

struct SettingsView: View {

    @ObservedObject private var mpManager = MasterPasswordManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var expiryHours: Int = MasterPasswordManager.shared.expiryHours
    @State private var showChangePassword = false
    @State private var errorMessage: String?
    @State private var successMessage: String?

    private let expiryOptions = [1, 2, 4, 8, 12, 24, 48]

    var body: some View {
        NavigationStack {
            Form {

                Section("Sécurité") {
                    Picker("Re-demander le mot de passe après", selection: $expiryHours) {
                        ForEach(expiryOptions, id: \.self) { h in
                            Text(h == 1 ? "1 heure" : "\(h) heures").tag(h)
                        }
                    }
                    .onChange(of: expiryHours) { _, newValue in
                        mpManager.setExpiryHours(newValue)
                    }

                    Button("Changer le mot de passe maître") {
                        showChangePassword = true
                    }

                    Button(role: .destructive) {
                        mpManager.lock()
                        dismiss()
                    } label: {
                        Label("Verrouiller le vault", systemImage: "lock")
                    }
                }

                Section {
                    NavigationLink(destination: SyncSettingsView()) {
                        Label("Synchronisation", systemImage: "arrow.triangle.2.circlepath")
                    }
                }

                Section("À propos") {
                    LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")
                    LabeledContent("Chiffrement", value: "AES-256-GCM (DEK + KEK)")
                    LabeledContent("Dérivation de clé", value: "PBKDF2-SHA256 · 400k iter.")
                    LabeledContent("Données associées", value: "vault · entrée · champ")
                    LabeledContent("Stockage", value: "SQLite · iCloud ou local")
                }

                if let msg = successMessage {
                    Section {
                        Text(msg).foregroundColor(.green)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Paramètres")
#if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
#endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fermer") { dismiss() }
                }
            }
            .sheet(isPresented: $showChangePassword) {
                ChangeMasterPasswordView { result in
                    switch result {
                    case .success:
                        successMessage = "Mot de passe modifié avec succès"
                    case .failure(let error):
                        errorMessage = error.localizedDescription
                    }
                }
            }
            .alert("Erreur", isPresented: Binding(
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
            Form {
                Section {
                    SecureField("Mot de passe actuel", text: $currentPassword)
                }
                Section {
                    SecureField("Nouveau mot de passe", text: $newPassword)
                    SecureField("Confirmer le nouveau mot de passe", text: $confirmPassword)
                } footer: {
                    Text("Seule la clé de chiffrement (KEK) est recalculée. Les données restent inchangées.")
                        .font(.caption)
                }
                if let err = errorMessage {
                    Section {
                        Text(err).foregroundColor(.red).font(.caption)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Changer le mot de passe")
#if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
#endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Confirmer") { submit() }
                        .disabled(currentPassword.isEmpty || newPassword.isEmpty || isLoading)
                }
            }
        }
    }

    private func submit() {
        guard newPassword == confirmPassword else {
            errorMessage = "Les nouveaux mots de passe ne correspondent pas"
            return
        }
        guard newPassword.count >= 8 else {
            errorMessage = "Le nouveau mot de passe doit faire au moins 8 caractères"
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
