import SwiftUI
import Combine

// MARK: - VaultManagerView

/// Create, rename, and delete vaults.
struct VaultManagerView: View {

    @EnvironmentObject private var vaultRegistry: VaultRegistry
    @Environment(\.dismiss) private var dismiss

    @State private var showCreateSheet  = false
    @State private var vaultToRename:  VaultRecord? = nil
    @State private var vaultToDelete:  VaultRecord? = nil
    // A vault whose deletion was blocked because it's still part of a sync group — shows the
    // "leave the group first / force delete / switch to it" choice instead of the ordinary
    // delete confirmation. Reported live (2026-07-30): deleting a synced vault via
    // deregisterSyncDevice(forVaultID:) only deregisters this device's own relay registration —
    // it never notifies the vault's peers (that's disableSync()'s sendLeave(), which only runs
    // against SyncStore.shared, i.e. the currently *active* vault's sync engine), so every other
    // device in the group is left with a permanently stale, undeleteable "ghost" peer.
    @State private var vaultBlockedFromDelete: VaultRecord? = nil
    @State private var errorMessage:   String?
    /// See Sync/VaultSyncAttention.swift — non-active vaults with sync configured that
    /// haven't been switched to in 7+ days, and so have silently stopped catching up with
    /// their own sync group.
    ///
    /// A real cache, not a plain computed property — this used to recompute from scratch (a
    /// fresh SyncStore(vaultID:) + several synchronous Keychain reads *per vault*) on every
    /// access, and it's read once per row inside the ForEach below, so a full registry rescan
    /// ran again for *every single row on every render* (O(vaults²) Keychain I/O per render).
    /// Found chasing the identical, worse-in-practice bug in EntryListView.staleVaults
    /// (reproduced live as a sustained "Not Responding" freeze, 2026-09-05) — same fix here.
    @State private var staleVaultIDs: Set<UUID> = []

    private func refreshStaleVaultIDs() {
        staleVaultIDs = Set(vaultRegistry.vaultsNeedingSyncAttention().map(\.id))
    }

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
                                if staleVaultIDs.contains(vault.id) {
                                    Label("Hasn't synced in a while", systemImage: "exclamationmark.circle.fill")
                                        .font(.caption2)
                                        .padding(.horizontal, 5).padding(.vertical, 2)
                                        .background(Color.red.opacity(0.15), in: Capsule())
                                        .foregroundStyle(Color.red)
                                        .help("Switch to this vault so it can catch up on sync traffic from its other devices.")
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
                                if SyncStore(vaultID: vault.id).isConfigured {
                                    vaultBlockedFromDelete = vault
                                } else {
                                    vaultToDelete = vault
                                }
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
            .onAppear { refreshStaleVaultIDs() }
            .onReceive(Timer.publish(every: 60, on: .main, in: .common).autoconnect()) { _ in
                refreshStaleVaultIDs()
            }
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
            .confirmationDialog(
                "\"\(vaultBlockedFromDelete?.name ?? "")\" is part of a sync group",
                isPresented: Binding(
                    get: { vaultBlockedFromDelete != nil },
                    set: { if !$0 { vaultBlockedFromDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Switch to this vault") {
                    if let v = vaultBlockedFromDelete {
                        vaultRegistry.activateVault(v)
                        dismiss()
                    }
                    vaultBlockedFromDelete = nil
                }
                // Only reachable when the vault's own master password is unavailable (otherwise
                // switch to it and use Settings › Sync › Leave group, which properly notifies
                // every peer via sendLeave()) — this path deregisters this device's own relay
                // registration but, unlike a real leave, never tells the other devices in the
                // group, leaving them with a permanently stale peer entry. Named to make that
                // trade-off explicit rather than silent.
                Button("Force delete (peers won't be notified)", role: .destructive) {
                    if let v = vaultBlockedFromDelete {
                        Task {
                            await SyncManager.shared.deregisterSyncDevice(forVaultID: v.id)
                            do {
                                try vaultRegistry.deleteVault(v)
                            } catch {
                                errorMessage = error.localizedDescription
                            }
                        }
                    }
                    vaultBlockedFromDelete = nil
                }
                Button("Cancel", role: .cancel) { vaultBlockedFromDelete = nil }
            } message: {
                Text("You must first leave the synchronization group (switch to this vault, then Settings › Sync › Leave group) before deleting it — otherwise its other devices will be left thinking it's still part of the group.")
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

    /// Called right after a successful create+activate, before this view's own `dismiss()` —
    /// lets a caller presenting this as a nested sheet (e.g. LockedVaultPickerView) also close
    /// its own outer sheet, instead of leaving it stranded open once the vault switch already
    /// happened underneath it. No-op by default so the existing VaultManagerView call site,
    /// which only ever needs this sheet to close itself, needs no changes.
    var onCreated: () -> Void = {}

    @State private var name = ""

    var body: some View {
        NavigationStack {
            FieldForm {
                FieldSection {
                    fieldRow("Vault name") {
                        TextField("e.g. Work, Family, Personal", text: $name)
                            .autocorrectionDisabled()
                    }
                } footer: {
                    Text("Each vault is a separate encrypted file with its own master password and sync settings.")
                }
            }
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
                        onCreated()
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
            FieldForm {
                FieldSection {
                    fieldRow("Vault name") {
                        TextField("", text: $name)
                            .autocorrectionDisabled()
                    }
                }
            }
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
