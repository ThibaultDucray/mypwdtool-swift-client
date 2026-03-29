import SwiftUI
import UniformTypeIdentifiers

struct EntryListView: View {

    @StateObject private var viewModel = EntryListViewModel()
    @State private var showCreateSheet = false
    @State private var selectedEntry: Entry?
    @State private var showDeleteConfirm = false
    @State private var entryToDelete: Entry?
    @State private var showCSVImporter = false
    @State private var showSettings = false

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            if let entry = selectedEntry {
                EntryDetailView(
                    viewModel: EntryDetailViewModel(mode: .edit(entry)),
                    onSaved: {
                        viewModel.loadEntries()
                        // Refresh selectedEntry with updated data
                        selectedEntry = viewModel.entries.first { $0.id == entry.id }
                    }
                )
            } else {
                ContentUnavailableView("Sélectionnez une entrée", systemImage: "key.fill")
            }
        }
        .onAppear { if DatabaseManager.shared.isOpen { viewModel.loadEntries() } }
        .onReceive(NotificationCenter.default.publisher(for: .newEntryRequested)) { _ in
            showCreateSheet = true
        }
        .sheet(isPresented: $showCreateSheet) {
            NavigationStack {
                EntryDetailView(
                    viewModel: EntryDetailViewModel(mode: .create),
                    onSaved: {
                        viewModel.loadEntries()
                        showCreateSheet = false
                    }
                )
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
        }
        .fileImporter(
            isPresented: $showCSVImporter,
            allowedContentTypes: [UTType.commaSeparatedText],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                do {
                    let data = try Data(contentsOf: url)
                    viewModel.importCSV(data: data)
                } catch {
                    viewModel.errorMessage = "Impossible de lire le fichier: \(error.localizedDescription)"
                }
            }
        }
        .alert("Erreur", isPresented: Binding(
            get: { viewModel.errorMessage != nil },
            set: { if !$0 { viewModel.errorMessage = nil } }
        )) {
            Button("OK") { viewModel.errorMessage = nil }
        } message: {
            Text(viewModel.errorMessage ?? "")
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            // Search + sort bar
            HStack {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                TextField("Rechercher…", text: $viewModel.searchText)
                    .textFieldStyle(.plain)
                if !viewModel.searchText.isEmpty {
                    Button { viewModel.searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundColor(.secondary)
                    }.buttonStyle(.plain)
                }
            }
            .padding(8)
            .background(Color.secondary.opacity(0.15))
            .cornerRadius(8)
            .padding(.horizontal, 12)
            .padding(.top, 8)

            List(selection: $selectedEntry) {
                ForEach(viewModel.filteredEntries) { entry in
                    EntryRowView(entry: entry)
                        .tag(entry)
                        .contextMenu {
                            Button(role: .destructive) {
                                entryToDelete = entry
                                showDeleteConfirm = true
                            } label: {
                                Label("Supprimer", systemImage: "trash")
                            }
                        }
                }
                .onDelete { offsets in
                    viewModel.deleteEntries(at: offsets)
                }
            }
            .listStyle(.sidebar)
        }
        .navigationTitle("Vault")
        .toolbar {
            // Actions "secondaires" (menus, tri, etc.)
            ToolbarItemGroup(placement: .secondaryAction) {
                Menu {
                    ForEach(SortOption.allCases) { option in
                        Button {
                            viewModel.sortOption = option
                        } label: {
                            HStack {
                                Text(option.rawValue)
                                if viewModel.sortOption == option {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Label("Trier", systemImage: "arrow.up.arrow.down")
                }

                Menu {
                    Button { showCreateSheet = true } label: {
                        Label("Nouveau", systemImage: "plus.square")
                    }
                    .keyboardShortcut("n", modifiers: [.command]) // bonus UX
                    .help("Nouvelle entrée")
                    Divider()
                    Button { showCSVImporter = true } label: {
                        Label("Importer CSV", systemImage: "square.and.arrow.down")
                    }
                    Button { showSettings = true } label: {
                        Label("Paramètres", systemImage: "gearshape")
                    }
                    Divider()
                    Button(role: .destructive) {
                        MasterPasswordManager.shared.lock()
                    } label: {
                        Label("Verrouiller", systemImage: "lock")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        
        .confirmationDialog("Supprimer cette entrée ?", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
            Button("Supprimer", role: .destructive) {
                if let entry = entryToDelete {
                    viewModel.deleteEntry(entry)
                    if selectedEntry?.id == entry.id { selectedEntry = nil }
                }
            }
            Button("Annuler", role: .cancel) {}
        }
    }
}

// MARK: - EntryRowView

struct EntryRowView: View {
    let entry: Entry

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: entry.entryType == .login ? "key.fill" : "creditcard.fill")
                .foregroundColor(entry.entryType == .login ? .accentColor : .orange)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                    .font(.body)
                    .lineLimit(1)
                if let username = entry.username, !username.isEmpty {
                    Text(username)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
        }
        .padding(.vertical, 4)
    }
}
