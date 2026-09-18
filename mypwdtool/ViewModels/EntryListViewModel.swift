import Foundation
import Combine

@MainActor
final class EntryListViewModel: ObservableObject {

    @Published var entries: [Entry] = []
    @Published var duplicateGroups: [DuplicateGroup] = []
    @Published var searchText: String = ""
    @Published var sortOption: SortOption = .nameAsc
    @Published var errorMessage: String?
    @Published var isLoading: Bool = false
    @Published var loadVersion: Int = 0
    /// Precomputed once per `loadEntries()` so `EntryRowView` never runs a synchronous SQLite
    /// query from inside `body` — it used to call `DatabaseManager.fetchAuditRecord(for:)`
    /// directly per row, on every re-render of every visible row. That's cheap for one row, but
    /// a List-wide re-render (e.g. every row's body re-evaluating during the animated layout
    /// pass a delete triggers) multiplied it by the row count, all synchronously on the main
    /// thread — reproduced live as a multi-second "Not Responding" hang on Delete (2026-09-08,
    /// `sample` showed ~1.8s inside SwiftUI's GraphHost/AttributeGraph layout machinery, not a
    /// deadlock — genuine CPU-bound work).
    @Published var breachedEntryIDs: Set<UUID> = []

    /// IDs of entries that appear in at least one duplicate group.
    var duplicateEntryIDs: Set<UUID> {
        Set(duplicateGroups.flatMap { $0.entries.map(\.id) })
    }

    private let db = DatabaseManager.shared
    private var cancellables = Set<AnyCancellable>()

    init() {
        // Chargement immédiat seulement si le DB est déjà ouvert.
        // Si openAsync() est encore en cours (premier lancement), on attend
        // la notification databaseDidOpen plutôt que d'appeler fetchAllEntries
        // sur un db nil (ce qui renvoie "out of memory" via sqlite3_errmsg(nil)).
        if db.isOpen {
            loadEntries()
            scheduleDuplicateRescan()
        }

        // Rechargement à chaque (ré)ouverture du DB — notamment après fallback
        // iCloud→local ou changement de vault.
        NotificationCenter.default
            .publisher(for: .databaseDidOpen)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.loadEntries()
                    self.scheduleDuplicateRescan()
                }
            }
            .store(in: &cancellables)

        // Keeps the row-level breach badge current after a background re-audit finishes,
        // without a full loadEntries() — see breachedEntryIDs's own doc comment.
        NotificationCenter.default
            .publisher(for: .passwordAuditDidUpdate)
            .sink { [weak self] _ in
                guard let self else { return }
                self.breachedEntryIDs = Set(
                    self.db.fetchAllAuditRecords().filter { $0.isBreached }.map { $0.entryID }
                )
            }
            .store(in: &cancellables)
    }

    // MARK: - Computed: filtered + sorted entries

    var sortedEntries: [Entry] { sorted(entries) }

    var filteredEntries: [Entry] {
        let filtered: [Entry]
        if searchText.isEmpty {
            filtered = entries
        } else {
            let q = searchText.lowercased()
            filtered = entries.filter {
                $0.name.lowercased().contains(q) ||
                ($0.username?.lowercased().contains(q) ?? false) ||
                $0.websites.contains { $0.lowercased().contains(q) }
            }
        }
        return sorted(filtered)
    }

    // MARK: - Load

    func loadEntries() {
        isLoading = true
        do {
            entries = try db.fetchAllEntries()
            let pairs = try db.fetchDuplicatePairs()
            duplicateGroups = DuplicateDetector.groupsFromPairs(pairs, entries: entries)
            breachedEntryIDs = Set(db.fetchAllAuditRecords().filter { $0.isBreached }.map { $0.entryID })
            loadVersion += 1
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    /// All duplicate-pair persistence goes through a single, debounced full rescan using
    /// `DuplicateDetector.detect(in:)` — the exact same two-pass (URL domain, then
    /// name-similarity, with URL-grouped entries excluded from the name pass) algorithm
    /// Android/Windows call directly. This file used to persist an independently-reconstructed
    /// pairs table instead (each entry's own pairwise similarity computed via `detectPairs`,
    /// merged via a separate union-find in `groupsFromPairs`) to avoid an O(n²) scan on every
    /// load — but that reconstruction is NOT equivalent to `detect(in:)`'s exclusion rule, so a
    /// single borderline name-similarity edge could transitively fuse two otherwise-unrelated
    /// URL-based groups. That produced wildly different duplicate counts across platforms on the
    /// same 818-entry test vault: 55 (this file's old algorithm) vs. 305 (Android/Windows'
    /// `detect(in:)`) vs. 317 (a corrupted intermediate state of this file's old algorithm, from
    /// a reconciliation attempt that turned out to be irrelevant once this was root-caused).
    /// Found live 2026-09-18. Persisting `detect(in:)`'s own output (via
    /// `DuplicateDetector.pairsForGroups`) instead guarantees the cached, displayed result
    /// matches a fresh `detect(in:)` scan exactly, by construction.
    private var duplicateRescanTask: Task<Void, Never>?

    /// Debounced (500ms of quiet) so a burst of individual changes — a bulk sync resync, a CSV
    /// import — coalesces into one O(n²) scan instead of one per entry.
    private func scheduleDuplicateRescan() {
        duplicateRescanTask?.cancel()
        duplicateRescanTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in self?.runDuplicateRescan() }
        }
    }

    private func runDuplicateRescan() {
        let snapshot = entries.filter { $0.deletedAt == nil }
        Task.detached(priority: .utility) { [weak self] in
            let groups = DuplicateDetector.detect(in: snapshot)
            let pairs = DuplicateDetector.pairsForGroups(groups)
            await MainActor.run { [weak self] in
                guard let self else { return }
                try? self.db.replaceAllDuplicatePairs(pairs)
                self.loadEntries()
            }
        }
    }

    /// Kept for call-site compatibility (local create/edit in EntryListView, CSV import) — a
    /// single changed/added entry can't be scored correctly in isolation against `detect(in:)`'s
    /// two-pass exclusion rule, so this just schedules the same debounced full rescan as
    /// everything else rather than doing its own narrower computation.
    func refreshDuplicates(for entry: Entry) {
        scheduleDuplicateRescan()
    }

    /// Also kept for call-site compatibility — same debounced full rescan.
    func refreshAllDuplicates() {
        scheduleDuplicateRescan()
    }

    // MARK: - Delete

    /// Moves the entry to the Bin (soft delete) — matches EntryDetailViewModel.deleteEntry
    /// exactly (see its doc comment): reversible, syncs via upsert, purged 30 days later.
    func deleteEntry(_ entry: Entry) {
        var updated = entry
        updated.deletedAt = Date()
        updated.updatedAt = Date()
        do {
            try db.updateEntry(updated)
            try? db.removeDuplicatePairs(for: entry.id)
            if let idx = entries.firstIndex(where: { $0.id == entry.id }) { entries[idx] = updated }
            SyncManager.shared.enqueueUpsert(updated)
            SecurityEventLogger.shared.log(.entryTrashed, detail: entry.name)
            PasswordHealthViewModel.runInBackground()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func deleteEntries(at offsets: IndexSet) {
        let toDelete = offsets.map { filteredEntries[$0] }
        toDelete.forEach { deleteEntry($0) }
    }

    /// The real, irreversible removal — matches EntryDetailViewModel.permanentlyDeleteEntry
    /// exactly. Only meaningful for an entry already in the Bin (deletedAt != nil).
    func permanentlyDeleteEntry(_ entry: Entry) {
        do {
            try db.deleteEntry(id: entry.id)
            try? db.removeDuplicatePairs(for: entry.id)
            SyncManager.shared.enqueueDelete(entryId: entry.id)
            entries.removeAll { $0.id == entry.id }
            SecurityEventLogger.shared.log(.entryDeleted, detail: entry.name)
            PasswordHealthViewModel.runInBackground()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Sort

    private func sorted(_ list: [Entry]) -> [Entry] {
        switch sortOption {
        case .nameAsc:    return list.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        case .nameDesc:   return list.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedDescending }
        case .updatedAsc: return list.sorted { $0.updatedAt < $1.updatedAt }
        case .updatedDesc:return list.sorted { $0.updatedAt > $1.updatedAt }
        }
    }

    // MARK: - CSV Import

    func importCSV(data: Data) {
        guard let key = MasterPasswordManager.shared.key,
              let vaultID = db.vaultID else {
            errorMessage = String(localized: "Vault locked")
            return
        }
        do {
            let result = try CSVImporter.importEntries(from: data, key: key, vaultID: vaultID)
            print("[Import] \(result.imported) entrée(s) à insérer")
            for entry in result.entries {
                try db.insertEntry(entry)
            }
            SecurityEventLogger.shared.log(.csvImported, detail: "\(result.imported)")
            loadEntries()
            for entry in result.entries { refreshDuplicates(for: entry) }
        } catch {
            print("[Import] erreur: \(error)")
            errorMessage = error.localizedDescription
        }
    }
}
