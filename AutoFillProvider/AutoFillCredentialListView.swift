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
        let logins = entries.filter { $0.entryType == .login && $0.encryptedPassword != nil }

        // When the user is actively searching, search all entries regardless of host
        if !searchText.isEmpty {
            let q = searchText.lowercased()
            return logins.filter {
                $0.name.lowercased().contains(q) ||
                $0.username?.lowercased().contains(q) == true ||
                $0.websites.contains { $0.lowercased().contains(q) }
            }
        }

        // No search text: filter by host across all stored URLs
        guard !host.isEmpty else { return logins }
        let h = host.lowercased()
        return logins.filter { entry in
            entry.name.lowercased().contains(h) ||
            entry.websites.contains { $0.lowercased().contains(h) }
        }
    }

    var body: some View {
        #if os(macOS)
        macOSBody
        #else
        iOSBody
        #endif
    }

    // MARK: - macOS
    // Popup is sized via preferredContentSize in CredentialProviderViewController
    // (320 × 480 pt). No NavigationStack — toolbar rendering is unreliable in
    // extension popups.

    #if os(macOS)
    private var macOSBody: some View {
        VStack(spacing: 0) {
            // ── Header: title + cancel ────────────────────────────────────
            HStack {
                Text(host.isEmpty ? String(localized: "Passwords") : host)
                    .font(.headline)
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(.plain)
                    .foregroundColor(.accentColor)
                    .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

            // ── Search bar ────────────────────────────────────────────────
            HStack {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                TextField("action.search", text: $searchText)
                    .textFieldStyle(.plain)
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            // ── Credential list ───────────────────────────────────────────
            if filtered.isEmpty {
                Spacer()
                ContentUnavailableView(
                    host.isEmpty ? "No password" : "No result for \(host)",
                    systemImage: "key.slash"
                )
                Spacer()
            } else {
                List(filtered) { entry in
                    Button { onSelect(entry) } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "key.fill")
                                .foregroundColor(.accentColor)
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.name)
                                    .font(.body)
                                    .lineLimit(1)
                                if let u = entry.username, !u.isEmpty {
                                    Text(u)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                    .foregroundColor(.primary)
                    .buttonStyle(.plain)
                }
                .listStyle(.plain)
            }
        }
    }
    #endif

    // MARK: - iOS

    #if os(iOS)
    private var iOSBody: some View {
        NavigationStack {
            Group {
                if filtered.isEmpty {
                    ContentUnavailableView(
                        host.isEmpty ? "No password" : "No result for \(host)",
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
            .searchable(text: $searchText, prompt: "action.search")
            .navigationTitle(host.isEmpty ? String(localized: "Passwords") : host)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
            }
        }
    }
    #endif
}
