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
            seedDuplicatesIfNeeded()
        }

        // Rechargement à chaque (ré)ouverture du DB — notamment après fallback
        // iCloud→local ou changement de vault.
        NotificationCenter.default
            .publisher(for: .databaseDidOpen)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.loadEntries()
                    self.seedDuplicatesIfNeeded()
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

    /// Triggers a full scan if the pairs table is empty (first launch or vault restore).
    private func seedDuplicatesIfNeeded() {
        guard duplicateGroups.isEmpty, entries.count > 1 else { return }
        refreshAllDuplicates()
    }

    /// Runs incremental duplicate detection for one entry off the main actor,
    /// then writes results to DB and reloads on main actor.
    func refreshDuplicates(for entry: Entry) {
        // A binned entry shouldn't itself flag other entries as duplicates, or vice versa.
        guard entry.deletedAt == nil else { return }
        let snapshot = entries.filter { $0.deletedAt == nil }
        Task.detached(priority: .utility) { [weak self] in
            // Pure CPU work — off main actor
            let pairs = DuplicateDetector.detectPairs(for: entry, in: snapshot)
            // DB write + reload — back on main actor
            await MainActor.run { [weak self] in
                guard let self else { return }
                try? self.db.upsertDuplicatePairs(for: entry.id, pairs: pairs)
                self.loadEntries()
            }
        }
    }

    /// Full re-scan of all entries off the main actor (first launch / vault restore).
    func refreshAllDuplicates() {
        let snapshot = entries.filter { $0.deletedAt == nil }
        Task.detached(priority: .utility) { [weak self] in
            // Compute all pairs off main actor
            let allPairs = snapshot.map { entry in
                (id: entry.id, pairs: DuplicateDetector.detectPairs(for: entry, in: snapshot))
            }
            // Write + reload on main actor
            await MainActor.run { [weak self] in
                guard let self else { return }
                for item in allPairs {
                    try? self.db.upsertDuplicatePairs(for: item.id, pairs: item.pairs)
                }
                self.loadEntries()
            }
        }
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
