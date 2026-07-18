import SwiftUI

// MARK: - VaultManagerView

/// Create, rename, and delete vaults.
struct VaultManagerView: View {

    @EnvironmentObject private var vaultRegistry: VaultRegistry
    @Environment(\.dismiss) private var dismiss

    @State private var showCreateSheet  = false
    @State private var vaultToRename:  VaultRecord? = nil
    @State private var vaultToDelete:  VaultRecord? = nil
    @State private var errorMessage:   String?

    var body: some View {
        NavigationStack {
            List {
                ForEach(vaultRegistry.vaults) { vault in
                    HStack(spacing: 12) {
                        Image(systemName: "lock.doc.fill")
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 24)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(vault.name).font(.body)
                                if vault.id == vaultRegistry.activeVaultID {
                                    Text("Active")
                                        .font(.caption2)
                                        .padding(.horizontal, 5).padding(.vertical, 2)
                                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            Text(vault.filename)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        Menu {
                            if vault.id != vaultRegistry.activeVaultID {
                                Button {
                                    vaultRegistry.activateVault(vault)
                                    dismiss()
                                } label: {
                                    Label("Switch to this vault", systemImage: "arrow.right.circle")
                                }
                            }
                            Button {
                                vaultToRename = vault
                            } label: {
                                Label("Rename…", systemImage: "pencil")
                            }
                            Divider()
                            Button(role: .destructive) {
                                vaultToDelete = vault
                            } label: {
                                Label("Delete…", systemImage: "trash")
                            }
                            .disabled(vaultRegistry.vaults.count <= 1)
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .foregroundStyle(.secondary)
                                .font(.system(size: 20))
                                .frame(width: 36, height: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.vertical, 2)
                }
            }
            .navigationTitle("Vaults")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        showCreateSheet = true
                    } label: {
                        Label("New vault", systemImage: "plus")
                    }
                }
            }
            .sheet(isPresented: $showCreateSheet) {
                VaultCreateView()
            }
            .sheet(item: $vaultToRename) { vault in
                VaultRenameView(vault: vault)
            }
            .confirmationDialog(
                "Delete \"\(vaultToDelete?.name ?? "")\"?",
                isPresented: Binding(
                    get: { vaultToDelete != nil },
                    set: { if !$0 { vaultToDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) {
                    if let v = vaultToDelete {
                        Task {
                            await SyncManager.shared.deregisterSyncDevice(forVaultID: v.id)
                            do {
                                try vaultRegistry.deleteVault(v)
                            } catch {
                                errorMessage = error.localizedDescription
                            }
                        }
                        vaultToDelete = nil
                    }
                }
                Button("Cancel", role: .cancel) { vaultToDelete = nil }
            } message: {
                Text("The vault file and all its contents will be permanently deleted. This cannot be undone.")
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
        #if os(macOS)
        .frame(minWidth: 400, minHeight: 320)
        #endif
    }
}

// MARK: - VaultCreateView

struct VaultCreateView: View {
    @EnvironmentObject private var vaultRegistry: VaultRegistry
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("e.g. Work, Family, Personal", text: $name)
                        .autocorrectionDisabled()
                } header: {
                    Text("Vault name")
                } footer: {
                    Text("Each vault is a separate encrypted file with its own master password and sync settings.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("New Vault")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        let vault = vaultRegistry.createVault(name: name.trimmingCharacters(in: .whitespaces))
                        vaultRegistry.activateVault(vault)
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 200)
        #endif
    }
}

// MARK: - VaultRenameView

struct VaultRenameView: View {
    let vault: VaultRecord
    @EnvironmentObject private var vaultRegistry: VaultRegistry
    @Environment(\.dismiss) private var dismiss

    @State private var name: String

    init(vault: VaultRecord) {
        self.vault = vault
        _name = State(initialValue: vault.name)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Vault name", text: $name)
                        .autocorrectionDisabled()
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Rename Vault")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        vaultRegistry.renameVault(vault, to: name.trimmingCharacters(in: .whitespaces))
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 180)
        #endif
    }
}
