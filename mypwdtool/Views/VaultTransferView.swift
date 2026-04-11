import SwiftUI

// MARK: - VaultTransferView

/// Sheet that lets the user copy or move an entry to a different vault.
struct VaultTransferView: View {

    let entryID: UUID
    let entryName: String
    /// Called just before the sheet dismisses on a successful Move, with the moved entry's ID.
    /// The caller should post any reload notifications in the sheet's `onDismiss` handler.
    var onMoved: ((UUID) -> Void)? = nil

    @EnvironmentObject private var vaultRegistry: VaultRegistry
    @Environment(\.dismiss) private var dismiss

    @State private var selectedVaultID: UUID? = nil
    @State private var targetPassword: String = ""
    @State private var isMove: Bool = false
    @State private var isTransferring: Bool = false
    @State private var errorMessage: String? = nil
    @State private var didSucceed: Bool = false
    @State private var succeededVaultName: String = ""

    private var otherVaults: [VaultRecord] {
        vaultRegistry.vaults.filter { $0.id != vaultRegistry.activeVaultID }
    }

    private var selectedVault: VaultRecord? {
        guard let id = selectedVaultID else { return nil }
        return otherVaults.first { $0.id == id }
    }

    var body: some View {
        NavigationStack {
            Form {
                // MARK: Entry info
                Section {
                    HStack {
                        Image(systemName: "key.fill")
                            .foregroundStyle(Color.accentColor)
                        Text(entryName)
                            .font(.body.weight(.semibold))
                    }
                } header: {
                    Text("Entry")
                }

                // MARK: Destination vault picker
                Section {
                    ForEach(otherVaults) { vault in
                        Button {
                            selectedVaultID = vault.id
                        } label: {
                            HStack {
                                Image(systemName: "lock.doc.fill")
                                    .foregroundStyle(Color.accentColor)
                                Text(vault.name)
                                    .foregroundStyle(Color.primary)
                                Spacer()
                                if selectedVaultID == vault.id {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("Destination vault")
                }

                // MARK: Target vault password
                if selectedVaultID != nil {
                    Section {
                        SecureField("Master password of \(selectedVault?.name ?? "vault")", text: $targetPassword)
                    } header: {
                        Text("Destination vault password")
                    } footer: {
                        Text("Required to re-encrypt the entry for the destination vault.")
                    }

                    Section {
                        Toggle("Move (delete from this vault after copying)", isOn: $isMove)
                    }
                }

                // MARK: Error
                if let err = errorMessage {
                    Section {
                        Text(err)
                            .foregroundStyle(.red)
                            .font(.callout)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(isMove ? "Move to Vault" : "Copy to Vault")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isTransferring {
                        ProgressView().controlSize(.small)
                    } else {
                        Button(isMove ? "Move" : "Copy") {
                            performTransfer()
                        }
                        .disabled(selectedVaultID == nil || targetPassword.isEmpty)
                    }
                }
            }
            .alert("Success", isPresented: $didSucceed) {
                Button("OK") {
                    // Signal the parent BEFORE dismissing so it can react in onDismiss
                    if isMove { onMoved?(entryID) }
                    dismiss()
                }
            } message: {
                Text(isMove
                     ? "Entry moved to \"\(succeededVaultName)\"."
                     : "Entry copied to \"\(succeededVaultName)\".")
            }
        }
    }

    // MARK: - Transfer

    private func performTransfer() {
        guard let vault = selectedVault else { return }
        isTransferring = true
        errorMessage = nil

        Task {
            do {
                try await VaultTransferService.transfer(
                    entryID: entryID,
                    to: vault,
                    targetPassword: targetPassword,
                    deleteFromSource: isMove)
                succeededVaultName = vault.name
                isTransferring = false
                didSucceed = true
            } catch {
                isTransferring = false
                errorMessage = error.localizedDescription
            }
        }
    }
}
