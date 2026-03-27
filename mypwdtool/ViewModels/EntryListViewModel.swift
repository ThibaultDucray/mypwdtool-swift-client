import Foundation
import Combine

@MainActor
final class EntryListViewModel: ObservableObject {

    @Published var entries: [Entry] = []
    @Published var searchText: String = ""
    @Published var sortOption: SortOption = .nameAsc
    @Published var errorMessage: String?
    @Published var isLoading: Bool = false

    private let db = DatabaseManager.shared

    // MARK: - Computed: filtered + sorted entries

    var filteredEntries: [Entry] {
        let filtered: [Entry]
        if searchText.isEmpty {
            filtered = entries
        } else {
            let q = searchText.lowercased()
            filtered = entries.filter {
                $0.name.lowercased().contains(q) ||
                ($0.username?.lowercased().contains(q) ?? false) ||
                ($0.website?.lowercased().contains(q) ?? false)
            }
        }
        return sorted(filtered)
    }

    // MARK: - Load

    func loadEntries() {
        isLoading = true
        do {
            entries = try db.fetchAllEntries()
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
        guard let key = MasterPasswordManager.shared.key else {
            errorMessage = "Vault verrouillé"
            return
        }
        do {
            let imported = try CSVImporter.importEntries(from: data, key: key)
            for entry in imported {
                try db.insertEntry(entry)
            }
            loadEntries()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
