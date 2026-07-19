import Foundation

// MARK: - Vault sync attention

/// Sync only ever runs for the currently-active vault (one poll loop per device, scoped to
/// whichever vault is active — see MyPwdTool-doc.md §3.1.2). That means a vault with sync
/// configured but left inactive for a long time silently stops receiving/sending anything
/// with its own sync group until the user manually switches back to it — messages just queue
/// up on the relay (bounded by its TTL) with no local indication anything is waiting.
///
/// This surfaces that as a lightweight, non-blocking nudge (a small badge + a changed tooltip
/// on the vault-manager entry points) rather than a silent gap — see EntryListView.swift's
/// sidebarToolbar and VaultManagerView.swift's row/list for where this is read.
///
/// Deliberately kept out of Models/VaultRegistry.swift: that file is compiled into the
/// AutoFillProvider/AutoFillProviderMac/MyPwdTool Extension targets too, which don't link
/// Sync/SyncStore.swift — referencing it there would break those targets (see the lesson
/// documented in project memory about shared-file edits).
extension VaultRegistry {

    /// Vaults other than the currently active one that have sync configured, have at least one
    /// other device actually paired (`isConfigured` alone only reflects this device's own
    /// registration — a vault where a group was created but nobody ever joined would otherwise
    /// false-positive here), and haven't been made active in at least `staleAfterDays` days
    /// (default 7).
    func vaultsNeedingSyncAttention(staleAfterDays: Int = 7) -> [VaultRecord] {
        let cutoff = Calendar.current.date(byAdding: .day, value: -staleAfterDays, to: Date()) ?? .distantPast
        return vaults.filter { vault in
            guard vault.id != activeVaultID else { return false }
            let store = SyncStore(vaultID: vault.id)
            return store.isConfigured
                && !store.peers.isEmpty
                && (vault.lastActiveAt ?? vault.createdAt) < cutoff
        }
    }
}
