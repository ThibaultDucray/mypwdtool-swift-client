import Foundation
import Combine

@MainActor
final class EntryListViewModel: ObservableObject {

    @Published var entries: [Entry] = []
    @Published var searchText: String = ""
    @Published var sortOption: SortOption = .nameAsc
    @Published var errorMessage: String?
    @Published var isLoading: Bool = false
    @Published var loadVersion: Int = 0

    private let db = DatabaseManager.shared
    private var cancellables = Set<AnyCancellable>()

    init() {
        // Chargement immédiat seulement si le DB est déjà ouvert.
        // Si openAsync() est encore en cours (premier lancement), on attend
        // la notification databaseDidOpen plutôt que d'appeler fetchAllEntries
        // sur un db nil (ce qui renvoie "out of memory" via sqlite3_errmsg(nil)).
        if db.isOpen {
            loadEntries()
        }

        // Rechargement à chaque (ré)ouverture du DB — notamment après fallback
        // iCloud→local ou changement de vault.
        NotificationCenter.default
            .publisher(for: .databaseDidOpen)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.loadEntries() }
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
            loadVersion += 1
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    // MARK: - Delete

    func deleteEntry(_ entry: Entry) {
        do {
            try db.deleteEntry(id: entry.id)
            entries.removeAll { $0.id == entry.id }
            SyncManager.shared.enqueueDelete(entryId: entry.id)
            SecurityEventLogger.shared.log(.entryDeleted, detail: entry.name)
            PasswordHealthViewModel.runInBackground()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func deleteEntries(at offsets: IndexSet) {
        let toDelete = offsets.map { filteredEntries[$0] }
        toDelete.forEach { deleteEntry($0) }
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
            let imported = try CSVImporter.importEntries(from: data, key: key, vaultID: vaultID)
            print("[Import] \(imported.count) entrée(s) à insérer")
            for entry in imported {
                try db.insertEntry(entry)
            }
            SecurityEventLogger.shared.log(.csvImported, detail: "\(imported.count)")
            loadEntries()
        } catch {
            print("[Import] erreur: \(error)")
            errorMessage = error.localizedDescription
        }
    }
}
