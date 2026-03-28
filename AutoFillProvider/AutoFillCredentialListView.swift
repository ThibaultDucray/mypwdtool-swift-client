import SwiftUI

/// Shown when the user browses credentials for a given host (or all credentials).
struct AutoFillCredentialListView: View {

    let host:     String          // e.g. "github.com" — empty = show all
    let onSelect: (Entry) -> Void
    let onCancel: () -> Void

    @State private var searchText = ""

    private var entries: [Entry] {
        (try? DatabaseManager.shared.fetchAllEntries()) ?? []
    }

    private var filtered: [Entry] {
        let logins = entries.filter { $0.entryType == .login }
        // First pass: entries matching the current host
        let candidates = host.isEmpty ? logins : logins.filter { entry in
            entry.website?.lowercased().contains(host.lowercased()) == true ||
            entry.name.lowercased().contains(host.lowercased())
        }
        if searchText.isEmpty { return candidates }
        let q = searchText.lowercased()
        return candidates.filter {
            $0.name.lowercased().contains(q) ||
            $0.username?.lowercased().contains(q) == true ||
            $0.website?.lowercased().contains(q) == true
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if filtered.isEmpty {
                    ContentUnavailableView(
                        host.isEmpty ? "Aucun mot de passe" : "Aucun résultat pour \(host)",
                        systemImage: "key.slash"
                    )
                } else {
                    List(filtered) { entry in
                        Button { onSelect(entry) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "key.fill")
                                    .foregroundColor(.accentColor)
                                    .frame(width: 24)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.name).font(.body)
                                    if let u = entry.username, !u.isEmpty {
                                        Text(u).font(.caption).foregroundColor(.secondary)
                                    }
                                }
                            }
                        }
                        .foregroundColor(.primary)
                    }
                }
            }
            .searchable(text: $searchText, prompt: "Rechercher…")
            .navigationTitle(host.isEmpty ? "Mots de passe" : host)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler", action: onCancel)
                }
            }
        }
    }
}
