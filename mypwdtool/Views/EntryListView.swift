import SwiftUI
import Combine

// MARK: - Filter

enum EntryTypeFilter: String, CaseIterable, Identifiable {
    case all        = "All"
    case favorites  = "Favorites"
    case logins     = "Login"
    case cards      = "Cards"
    case totp       = "2FA"
    case duplicates = "Duplicates"
    case bin        = "Bin"

    var id: String { rawValue }

    /// Returns whether this entry matches the filter.
    /// `duplicateIDs` is only consulted for the `.duplicates` case.
    /// Every case except `.bin` is expected to be evaluated against an already-Bin-excluded
    /// list (see `EntryListView.displayedEntries`) — `.bin` is the one place a soft-deleted
    /// entry is ever shown.
    func matches(_ entry: Entry, duplicateIDs: Set<UUID> = []) -> Bool {
        switch self {
        case .all:        return true
        case .favorites:  return entry.isFavorite
        case .logins:     return entry.entryType == .login
        case .cards:      return entry.entryType == .card
        case .totp:       return !(entry.encryptedTOTPSecret ?? "").isEmpty
        case .duplicates: return duplicateIDs.contains(entry.id)
        case .bin:        return entry.deletedAt != nil
        }
    }

    var systemImage: String {
        switch self {
        case .all:        return "square.grid.2x2"
        case .favorites:  return "star.fill"
        case .logins:     return "key.fill"
        case .cards:      return "creditcard.fill"
        case .totp:       return "lock.shield"
        case .duplicates: return "doc.on.doc"
        case .bin:        return "trash"
        }
    }
}

// MARK: - Search scope

enum SearchScope: String, CaseIterable, Identifiable {
    case all      = "All fields"
    case name     = "Name"
    case username = "Username"
    case website  = "URL"

    var id: String { rawValue }
}

// MARK: - EntryListView

struct EntryListView: View {

    @StateObject private var viewModel = EntryListViewModel()
    // The cloud icon reads `.isConfigured` directly below — without this subscription, SwiftUI
    // has no observed @Published dependency telling it to re-render this view when sync is
    // enabled/disabled, so the icon only updated by coincidence whenever something unrelated
    // (e.g. selecting a different entry) happened to trigger a re-render. Reported live
    // (2026-07-31): the icon stayed filled after leaving a sync group / disabling sync.
    @StateObject private var syncManager = SyncManager.shared

    // Two-state selection:
    // listSelection  — what the List visually highlights (may differ briefly during unsaved-changes alert)
    // selectedEntryID — confirmed selection that drives the detail panel
    @State private var listSelection: UUID?
    @State private var selectedEntryID: UUID?

    // Unsaved-changes guard
    @State private var detailIsDirty = false
    @State private var pendingSelectionID: UUID?
    @State private var showUnsavedAlert = false

    // Filter / search
    @State private var typeFilter: EntryTypeFilter = .all
    @State private var searchScope: SearchScope = .all
    @State private var showAdvancedSearch = false

    // Sheets / dialogs
    @State private var showCreateSheet      = false
    @State private var showDeleteConfirm    = false
    @State private var entryToDelete: Entry?
    @State private var showSettings         = false
    @State private var showSyncSettings     = false
    @State private var showHealthAudit      = false
    @State private var showVaultManager     = false
    // `staleVaults` used to be a plain computed property re-evaluated on every single `body`
    // pass (not just the intended 60s timer below) — and vaultsNeedingSyncAttention() does
    // synchronous Keychain reads (a fresh SyncStore(vaultID:) per vault, each hitting Keychain
    // several times) for every non-active vault, every time it's called. Any *other* reason the
    // view re-rendered — e.g. the delete confirmation's dismiss animation, which SwiftUI
    // re-evaluates body for on every animation frame — triggered the same full Keychain-scan
    // pass again and again, dozens of times a second, each one blocking the main thread. That's
    // a real, sustained "Not Responding" freeze, reproduced live clicking Delete (2026-09-05),
    // not a deadlock. Now a real cache: computed once on appear and once per timer tick only.
    @State private var staleVaultsCache: [VaultRecord] = []

    private func refreshStaleVaults() {
        staleVaultsCache = vaultRegistry.vaultsNeedingSyncAttention()
    }
    @EnvironmentObject private var vaultRegistry: VaultRegistry
    /// Entry to select once the health-audit sheet has fully dismissed.
    @State private var pendingHealthEntryID: UUID? = nil
    @Environment(\.openURL) private var openURL
    @AppStorage("appLanguage") private var appLanguage: String = ""
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    // Computed selection (confirmed UUID → Entry)
    private var selectedEntry: Entry? {
        guard let id = selectedEntryID else { return nil }
        return viewModel.entries.first { $0.id == id }
    }

    // Filtered + sorted display list
    private var displayedEntries: [Entry] {
        let dupIDs = viewModel.duplicateEntryIDs
        // Every filter except .bin operates only on active (non-Bin) entries — a soft-deleted
        // entry should never surface under All/Favorites/Login/Cards/2FA/Duplicates.
        let base = viewModel.sortedEntries
            .filter { typeFilter == .bin || $0.deletedAt == nil }
            .filter { typeFilter.matches($0, duplicateIDs: dupIDs) }
        let q = viewModel.searchText.lowercased()
        guard !q.isEmpty else { return base }
        return base.filter { entry in
            switch searchScope {
            case .all:
                return entry.name.lowercased().contains(q)
                    || (entry.username?.lowercased().contains(q) ?? false)
                    || (entry.website?.lowercased().contains(q) ?? false)
            case .name:
                return entry.name.lowercased().contains(q)
            case .username:
                return entry.username?.lowercased().contains(q) ?? false
            case .website:
                return entry.website?.lowercased().contains(q) ?? false
            }
        }
    }

    var body: some View {
        withSheetsAndAlerts(navigationSplitView)
    }

    @ViewBuilder
    private func withSheetsAndAlerts<Content: View>(_ content: Content) -> some View {
        content
            .sheet(isPresented: $showCreateSheet) {
                NavigationStack {
                    EntryDetailView(
                        mode: .create,
                        onSaved: { savedID in
                            viewModel.loadEntries()
                            selectedEntryID = savedID
                            showCreateSheet = false
                            let allEntries: [Entry] = viewModel.entries
                            if let saved = allEntries.first(where: { (e: Entry) -> Bool in e.id == savedID }) {
                                viewModel.refreshDuplicates(for: saved)
                            }
                        }
                    )
                }
            }
            .sheet(isPresented: $showSettings) {
                SettingsView()
                    #if os(macOS)
                    .frame(minWidth: 520, minHeight: 580)
                    #endif
            }
            .sheet(isPresented: $showSyncSettings) {
                NavigationStack {
                    SyncSettingsView()
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Close") { showSyncSettings = false }
                            }
                        }
                }
                #if os(macOS)
                .frame(minWidth: 480, minHeight: 520)
                #endif
            }
            .sheet(isPresented: $showHealthAudit, onDismiss: {
                // Apply deferred navigation AFTER the sheet is fully gone so
                // SwiftUI's NavigationSplitView state is stable.
                if let id = pendingHealthEntryID {
                    selectedEntryID    = id
                    listSelection      = id
                    pendingHealthEntryID = nil
                }
            }) {
                NavigationStack {
                    PasswordHealthView(onSelectEntry: { (entryID: UUID) -> Void in
                        pendingHealthEntryID = entryID
                        showHealthAudit = false
                    })
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { showHealthAudit = false }
                        }
                    }
                }
                #if os(macOS)
                .frame(minWidth: 480, minHeight: 520)
                #endif
            }
            .alert("Unsaved changes", isPresented: $showUnsavedAlert) {
                Button("Discard", role: .destructive) {
                    selectedEntryID = pendingSelectionID
                    detailIsDirty = false
                    pendingSelectionID = nil
                }
                Button("Cancel", role: .cancel) {
                    // Revert list highlight back to the confirmed selection
                    listSelection = selectedEntryID
                    pendingSelectionID = nil
                }
            } message: {
                Text("You have unsaved changes. Discard them?")
            }
            .alert("Error", isPresented: Binding(
                get: { viewModel.errorMessage != nil },
                set: { if !$0 { viewModel.errorMessage = nil } }
            )) {
                Button("OK") { viewModel.errorMessage = nil }
            } message: {
                Text(viewModel.errorMessage ?? "")
            }
    }

    private var navigationSplitView: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            if let entry = selectedEntry {
                EntryDetailView(
                    mode: .edit(entry),
                    onSaved: { savedID in
                        viewModel.loadEntries()
                        selectedEntryID = savedID
                        let allEntries: [Entry] = viewModel.entries
                        if let saved = allEntries.first(where: { (e: Entry) -> Bool in e.id == savedID }) {
                            viewModel.refreshDuplicates(for: saved)
                        }
                    },
                    onDirtyChanged: { dirty in
                        detailIsDirty = dirty
                    },
                    onDeleted: { _ in
                        viewModel.loadEntries()
                        selectedEntryID = nil
                        listSelection = nil
                        detailIsDirty = false
                    },
                    onSelectSimilarEntry: { id in
                        selectedEntryID = id
                        listSelection = id
                    }
                )
                // Force full recreation (incl. @StateObject) when the selected entry changes
                .id(selectedEntryID)
            } else if vaultIsEmpty {
                // Reported live (2026-12): a brand-new vault's detail pane said "Select an entry",
                // which makes no sense when there's nothing in the list yet to select.
                ContentUnavailableView(
                    "Your vault is empty",
                    systemImage: "key.fill",
                    description: Text("Create your first entry with the \"+\" button above.")
                )
            } else {
                ContentUnavailableView("Select an entry", systemImage: "key.fill")
            }
        }
        #if os(macOS)
        .toolbar(removing: .sidebarToggle)
        .navigationTitle("My Pwd Tool — \(vaultRegistry.activeVault?.name ?? "Vault")")
        #endif
        .onAppear {
            if DatabaseManager.shared.isOpen { viewModel.loadEntries() }
            refreshStaleVaults()
        }
        .onReceive(Timer.publish(every: 60, on: .main, in: .common).autoconnect()) { _ in
            refreshStaleVaults()
        }
        .onReceive(NotificationCenter.default.publisher(for: .newEntryRequested)) { _ in
            showCreateSheet = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .manageVaultsRequested)) { _ in
            showVaultManager = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .settingsRequested)) { _ in
            showSettings = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .entryTransferCompleted)) { note in
            viewModel.loadEntries()
            if let moved = note.object as? NSUUID, selectedEntryID == UUID(uuidString: moved.uuidString) {
                selectedEntryID = nil
                listSelection = nil
                detailIsDirty = false
            }
        }
        // When listSelection changes, check for unsaved changes before accepting
        .onChange(of: listSelection) { _, new in
            guard new != selectedEntryID else { return }
            if detailIsDirty {
                pendingSelectionID = new
                showUnsavedAlert = true
            } else {
                selectedEntryID = new
            }
        }
        // Keep listSelection in sync when selectedEntryID changes from other sources
        // (save navigation, ghost-entry cleanup, etc.)
        .onChange(of: selectedEntryID) { _, new in
            if listSelection != new { listSelection = new }
        }
        // Ghost entry: clear selection if the entry was deleted on another device
        .onChange(of: viewModel.loadVersion) { _, _ in
            if let id = selectedEntryID,
               !viewModel.entries.contains(where: { $0.id == id }) {
                selectedEntryID = nil
                detailIsDirty = false
            }
        }
        // When search text changes, auto-select first visible entry if current is filtered out
        .onChange(of: viewModel.searchText) { _, _ in
            if let id = selectedEntryID,
               !displayedEntries.contains(where: { $0.id == id }),
               let first = displayedEntries.first {
                selectedEntryID = first.id
            }
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            searchFilterBar
            if showAdvancedSearch {
                advancedSearchBar
            }
            entryList
        }
        #if os(macOS)
        .navigationTitle(vaultRegistry.activeVault.map { "mypwdtool – \($0.name)" } ?? "mypwdtool")
        #else
        .navigationTitle(vaultRegistry.activeVault?.name ?? "Vault")
        #endif
        .toolbar { sidebarToolbar }
        #if os(iOS)
        // On a wide split view (iPad, a foldable's unfolded inner screen) the sidebar column had
        // no width preference at all, so the system picked a fairly narrow default — too narrow
        // for the vault name plus the toolbar's 4 icons (Sort/+/Health/…) to share one nav-bar row
        // without truncating the name ("Per…" for "Personal", reported live on an iPhone-class
        // foldable 2026-11-23). A wider minimum/ideal gives that row the room it needs, instead of
        // trying to relocate the icons elsewhere — this doesn't affect the compact/iPhone layout,
        // where the sidebar and detail aren't shown side-by-side at all.
        .navigationSplitViewColumnWidth(min: 380, ideal: 460, max: 600)
        #endif
        .sheet(isPresented: $showVaultManager) {
            VaultManagerView()
                .environmentObject(vaultRegistry)
        }
        .confirmationDialog(
            entryToDelete?.deletedAt != nil ? "Permanently delete this entry?" : "Delete this entry?",
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button(entryToDelete?.deletedAt != nil ? "Delete Permanently" : "Delete", role: .destructive) {
                if let entry = entryToDelete {
                    if entry.deletedAt != nil {
                        viewModel.permanentlyDeleteEntry(entry)
                    } else {
                        viewModel.deleteEntry(entry)
                    }
                    if selectedEntryID == entry.id {
                        selectedEntryID = nil
                        detailIsDirty = false
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: - Search + filter bar

    private var searchFilterBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 14, weight: .medium))
                TextField("Search…", text: $viewModel.searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                if !viewModel.searchText.isEmpty {
                    Button {
                        viewModel.searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))

            // Advanced search toggle
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showAdvancedSearch.toggle()
                }
            } label: {
                Image(systemName: showAdvancedSearch
                      ? "line.3.horizontal.decrease.circle.fill"
                      : "line.3.horizontal.decrease.circle")
                    .font(.system(size: 18))
                    .foregroundStyle(showAdvancedSearch ? Color.accentColor : Color.secondary)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Advanced search")

            // Type filter menu
            Menu {
                let allEntries = viewModel.entries
                let entries    = allEntries.filter { $0.deletedAt == nil }
                let dupIDs     = viewModel.duplicateEntryIDs
                ForEach(EntryTypeFilter.allCases) { filter in
                    let count: Int = {
                        switch filter {
                        case .all:        return entries.count
                        case .favorites:  return entries.filter(\.isFavorite).count
                        case .logins:     return entries.filter { $0.entryType == .login }.count
                        case .cards:      return entries.filter { $0.entryType == .card }.count
                        case .totp:       return entries.filter { !($0.encryptedTOTPSecret ?? "").isEmpty }.count
                        case .duplicates: return dupIDs.count
                        case .bin:        return allEntries.filter { $0.deletedAt != nil }.count
                        }
                    }()
                    Button {
                        typeFilter = filter
                    } label: {
                        Label(count > 0 ? "\(filter.rawValue)  (\(count))" : filter.rawValue,
                              systemImage: filter.systemImage)
                    }
                    // A category with nothing in it (e.g. no cards yet) was previously just as
                    // clickable as a populated one, which is exactly what confused a first-time
                    // user into thinking the filter button was broken (feedback 2026-12).
                    // Disabling empty ones still lets "All" through even on a brand-new vault.
                    .disabled(count == 0 && filter != .all)
                }
            } label: {
                Image(systemName: typeFilter.systemImage)
                    .font(.system(size: 16))
                    .foregroundStyle(typeFilter == .all ? Color.secondary : Color.accentColor)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Filter by type")
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    // MARK: - Advanced search scope chips

    private var advancedSearchBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(SearchScope.allCases) { scope in
                    Button {
                        searchScope = scope
                    } label: {
                        Text(LocalizedStringKey(scope.rawValue))
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(
                                searchScope == scope
                                    ? Color.accentColor
                                    : Color.secondary.opacity(0.15),
                                in: Capsule()
                            )
                            .foregroundStyle(searchScope == scope ? Color.white : Color.primary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 6)
        }
    }

    // MARK: - Entry list

    /// True once the vault has no live entries at all (ignoring Bin) — distinct from a search or
    /// filter simply matching nothing. Drives the "create your first entry" empty state, which a
    /// first-time user otherwise mistook for the app being broken or the filter button not working
    /// (feedback 2026-12).
    private var vaultIsEmpty: Bool {
        !viewModel.entries.contains { $0.deletedAt == nil }
    }

    private var entryList: some View {
        List(selection: $listSelection) {
            if vaultIsEmpty && viewModel.searchText.isEmpty && typeFilter == .all {
                ContentUnavailableView(
                    "Your vault is empty",
                    systemImage: "key.fill",
                    description: Text("Create your first entry with the \"+\" button above.")
                )
                .listRowSeparator(.hidden)
            }
            ForEach(displayedEntries) { entry in
                EntryRowView(entry: entry, isBreached: viewModel.breachedEntryIDs.contains(entry.id))
                    .tag(entry.id)
                    .listRowSeparator(.visible)
                    .contextMenu {
                        Button(role: .destructive) {
                            entryToDelete = entry
                            showDeleteConfirm = true
                        } label: {
                            entry.deletedAt != nil
                                ? Label("Delete Permanently", systemImage: "trash.slash")
                                : Label("Delete", systemImage: "trash")
                        }
                    }
            }
            .onDelete { offsets in
                let toDelete = offsets.map { displayedEntries[$0] }
                // A swipe on a Bin entry must match long-press: permanent delete, behind the same
                // confirmation. Only the normal-list swipe is a plain move-to-Bin.
                if let binEntry = toDelete.first(where: { $0.deletedAt != nil }) {
                    entryToDelete = binEntry
                    showDeleteConfirm = true
                    return
                }
                toDelete.forEach { entry in
                    viewModel.deleteEntry(entry)
                    if selectedEntryID == entry.id {
                        selectedEntryID = nil
                        detailIsDirty = false
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }

    // MARK: - Vault sync attention

    /// Non-active vaults that have sync configured and have gone unattended for 7+ days —
    /// see Sync/VaultSyncAttention.swift for why this matters (sync only runs for the
    /// active vault, so an inactive-but-synced vault silently stops catching up).
    private var staleVaults: [VaultRecord] { staleVaultsCache }

    /// Short enough to use as a menu item's own label (iOS) without wrapping/truncating —
    /// the fuller explanation lives in `vaultAttentionTooltip` (macOS .help()) and in the
    /// per-row pill in VaultManagerView.
    private var vaultAttentionShortLabel: String {
        guard !staleVaults.isEmpty else { return String(localized: "Manage vaults…") }
        if staleVaults.count == 1 {
            return String(localized: "\"\(staleVaults[0].name)\" needs sync")
        }
        return String(localized: "\(staleVaults.count) vaults need sync")
    }

    private var vaultAttentionTooltip: String {
        guard !staleVaults.isEmpty else { return String(localized: "Manage Vaults") }
        if staleVaults.count == 1 {
            return String(localized: "\"\(staleVaults[0].name)\" hasn't synced in a while — switch to it to catch up")
        }
        return String(localized: "\(staleVaults.count) vaults haven't synced in a while — switch to them to catch up")
    }

    // MARK: - Toolbar

    #if os(iOS)
    @ViewBuilder
    private var sortMenu: some View {
        Menu {
            ForEach(SortOption.allCases) { option in
                Button {
                    viewModel.sortOption = option
                } label: {
                    HStack {
                        Text(LocalizedStringKey(option.rawValue))
                        if viewModel.sortOption == option {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
        }
    }

    @ViewBuilder
    private var newEntryButton: some View {
        Button { showCreateSheet = true } label: {
            Image(systemName: "plus")
        }
    }

    @ViewBuilder
    private var healthButton: some View {
        Button { showHealthAudit = true } label: {
            Image(systemName: "checkmark.shield")
        }
        .help("Password Health")
    }

    @ViewBuilder
    private var moreMenu: some View {
        Menu {
            Button { showSyncSettings = true } label: {
                Label("Sync", systemImage: syncManager.isConfigured ? "cloud.fill" : "cloud")
            }
            Button { showSettings = true } label: {
                Label("Settings", systemImage: "gearshape")
            }
            Button {
                openURL(WebsiteLink.url(path: "using-mypwdtool/", appLanguage: appLanguage))
            } label: {
                Label("Help", systemImage: "questionmark.circle")
            }
            Divider()
            Button { showVaultManager = true } label: {
                if staleVaults.isEmpty {
                    Label("Manage vaults…", systemImage: "lock.doc")
                } else {
                    Label(vaultAttentionShortLabel, systemImage: "exclamationmark.circle.fill")
                }
            }
            Divider()
            Button(role: .destructive) {
                MasterPasswordManager.shared.lock()
            } label: {
                Label("Lock", systemImage: "lock")
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "ellipsis.circle")
                if !staleVaults.isEmpty {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 7, height: 7)
                        .offset(x: 5, y: -4)
                }
            }
        }
    }

    #endif

    @ToolbarContentBuilder
    private var sidebarToolbar: some ToolbarContent {
        #if os(iOS)
        // iOS: kept to THREE icon buttons + the "…" menu in a single .topBarTrailing group —
        // Sort | + | Health | ⋯. iPadOS's NavigationSplitView sidebar column silently drops
        // ToolbarItemGroup items past a certain count instead of overflowing them into a "More"
        // menu the way a full-width NavigationStack does (confirmed live 2026-08-18: Sync and
        // Settings were simply missing, in both orientations, no error). Sync and Settings moved
        // into the "…" menu below, which already renders reliably — same fix shape as macOS's
        // .secondaryAction grouping, just via a manual menu instead of the system-provided one.
        // Rendered the same way at every width, including the regular-width foldable inner
        // screen — see `sidebar`'s `.navigationSplitViewColumnWidth` comment for why that case
        // gets a wider column instead of a relocated/custom toolbar.
        ToolbarItemGroup(placement: .topBarTrailing) {
            sortMenu
            newEntryButton
            healthButton
            moreMenu
        }
        #else
        // macOS: all actions in secondaryAction so overflow order is predictable.
        // Left→right: Sort · New · Health · Settings · Vaults
        ToolbarItemGroup(placement: .secondaryAction) {
            Menu {
                ForEach(SortOption.allCases) { option in
                    Button {
                        viewModel.sortOption = option
                    } label: {
                        HStack {
                            Text(LocalizedStringKey(option.rawValue))
                            if viewModel.sortOption == option {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Label("Sort", systemImage: "arrow.up.arrow.down")
            }

            Button {
                showCreateSheet = true
            } label: {
                Label("New", systemImage: "plus")
            }
            .keyboardShortcut("n", modifiers: [.command])
            .help("New Entry")

            Button { showHealthAudit = true } label: {
                Image(systemName: "checkmark.shield")
            }
            .help("Password Health")

            Button { showSyncSettings = true } label: {
                Image(systemName: syncManager.isConfigured ? "cloud.fill" : "cloud")
            }
            .help("Sync")

            Button {
                showSettings = true
            } label: {
                Image(systemName: "gearshape")
            }
            .help("Settings")

            Button { showVaultManager = true } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "lock.doc")
                    if !staleVaults.isEmpty {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 7, height: 7)
                            .offset(x: 5, y: -4)
                    }
                }
            }
            .help(vaultAttentionTooltip)
        }
        #endif
    }
}

// MARK: - EntryRowView

struct EntryRowView: View {
    let entry: Entry
    // Passed in from EntryListViewModel.breachedEntryIDs (precomputed once per load) rather than
    // querying `password_audit` directly here — this used to run a synchronous SQLite prepare/
    // step/finalize per row on every body re-evaluation, which multiplied across every visible
    // row during a List-wide animated re-render (e.g. the layout pass a Delete triggers) into a
    // multi-second main-thread hang. Reproduced live 2026-09-08 via `sample`.
    let isBreached: Bool

    private var iconColors: (Color, Color) {
        entry.entryType == .login
            ? (Color(red: 0.33, green: 0.34, blue: 0.98), Color(red: 0.18, green: 0.55, blue: 0.98))
            : (Color(red: 0.98, green: 0.55, blue: 0.18), Color(red: 0.98, green: 0.80, blue: 0.10))
    }

    private var firstDomain: String? {
        entry.websites.lazy.compactMap { DuplicateDetector.extractDomain($0) }.first
    }

    var body: some View {
        HStack(spacing: 10) {
            FaviconView(
                domain: firstDomain,
                fallbackSystemImage: entry.entryType == .login ? "key.fill" : "creditcard.fill",
                gradientColors: iconColors,
                size: 32
            )

            VStack(alignment: .leading, spacing: 1) {
                Text(entry.name)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                if let sub = entry.username ?? entry.website, !sub.isEmpty {
                    Text(sub)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if entry.isFavorite {
                Image(systemName: "star.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.yellow)
            }
            if isBreached {
                Image(systemName: "shield.slash.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(.red)
            }
        }
        .padding(.vertical, 3)
    }
}
