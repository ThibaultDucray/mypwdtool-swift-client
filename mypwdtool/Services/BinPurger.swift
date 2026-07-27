import Foundation

/// Permanently removes entries that have sat in the Bin (see Entry.deletedAt /
/// EntryTypeFilter.bin) longer than the retention period. Called on every app foreground —
/// see RootView's scenePhase handler in mypwdtoolApp.swift, which fires on cold launch too, so
/// "at every app start" and "once a day while the app is used regularly" both fall out of the
/// same hook without needing a real background scheduler.
enum BinPurger {
    static let retentionDays = 30

    /// Safe to call whenever the DB is open, even before the vault is unlocked — the scan reads
    /// only unencrypted metadata (`deletedAt`), and removal goes through the same
    /// `deleteEntry` + `enqueueDelete` path the user's own "Delete Permanently" button uses, so
    /// it converges to every other device via the ordinary sync protocol, not a new mechanism.
    static func purgeExpiredEntries() {
        let db = DatabaseManager.shared
        guard db.isOpen, let entries = try? db.fetchAllEntries() else { return }
        let cutoff = Date().addingTimeInterval(-Double(retentionDays) * 24 * 3600)

        for entry in entries {
            guard let deletedAt = entry.deletedAt, deletedAt < cutoff else { continue }
            try? db.deleteEntry(id: entry.id)
            SyncManager.shared.enqueueDelete(entryId: entry.id)
            SecurityEventLogger.shared.log(.entryDeleted, detail: entry.name)
        }
    }
}
