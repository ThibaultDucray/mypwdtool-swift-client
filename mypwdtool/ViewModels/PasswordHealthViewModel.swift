import Foundation
import Combine

// MARK: - PasswordHealthViewModel

@MainActor
final class PasswordHealthViewModel: ObservableObject {

    @Published var issues:        [PasswordIssue] = []
    @Published var isLoading:     Bool = false
    @Published var isRefreshing:  Bool = false
    @Published var errorMessage:  String? = nil
    @Published var lastAuditedAt: Date? = nil

    // HIBP bulk check — the actual scan/progress state lives in BreachCheckService.shared now,
    // not here (see the MARK below); nothing to publish in this view model for it.

    // MARK: Derived lists

    var weakEntries:    [PasswordIssue] { issues.filter { $0.isWeak    } }
    var reusedEntries:  [PasswordIssue] { issues.filter { $0.isReused  } }
    var outdatedEntries:[PasswordIssue] { issues.filter { $0.isOutdated} }
    var breachedEntries:[PasswordIssue] { issues.filter { $0.isBreached } }

    var affectedCount: Int { issues.filter { $0.hasAnyIssue }.count }

    var healthScore: Int {
        guard !issues.isEmpty else { return 100 }
        let ratio = Double(affectedCount) / Double(issues.count)
        return max(0, Int((1.0 - ratio) * 100))
    }

    // MARK: - Load (instant from DB + background refresh)

    private var refreshTask: Task<Void, Never>?

    func load() {
        errorMessage = nil
        loadFromDB(purgeFirst: true)
        if issues.isEmpty { isLoading = true }
        // Cancel any stuck/previous refresh so an explicit Refresh always starts fresh
        refreshTask?.cancel()
        isRefreshing = false
        startBackgroundRefresh()
    }

    // MARK: - Background re-audit (debounced, event-driven)

    private static var pendingAuditTask: Task<Void, Never>? = nil

    /// Call this after any vault mutation. Calls within 500 ms are coalesced.
    static func runInBackground() {
        pendingAuditTask?.cancel()
        pendingAuditTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }

            let db = DatabaseManager.shared
            // A Bin (soft-deleted) entry is pending permanent deletion and shouldn't be
            // flagged as weak/reused/breached — same reasoning as excluding it from
            // extensions/AutoFill (see DatabaseManager.fetchActiveEntries()). Reported live
            // (2026-07-31).
            guard let key     = MasterPasswordManager.shared.key,
                  let vaultID = db.vaultID,
                  let entries = try? db.fetchActiveEntries().filter({ $0.entryType == .login })
            else { return }
            let rotationDates = db.fetchLatestPasswordChangeDates()
            let capturedVaultID = vaultID   // snapshot — validate before writing

            Task.detached(priority: .utility) {
                do {
                    let result = try buildPasswordIssues(
                        entries: entries, key: key,
                        vaultID: vaultID, rotationDates: rotationDates
                    )
                    await MainActor.run {
                        // Discard results if the active vault changed while we were working
                        guard DatabaseManager.shared.vaultID == capturedVaultID else { return }
                        PasswordHealthViewModel.persistAuditRecordsStatic(result)
                    }
                } catch {
                    print("[Audit] background task failed: \(error)")
                }
            }
        }
    }

    // MARK: - Private: load from DB (main actor, fast)

    private func loadFromDB(purgeFirst: Bool = false) {
        let db = DatabaseManager.shared
        guard db.isOpen else { return }
        if purgeFirst { db.purgeOrphanedAuditRecords() }
        let records = db.fetchAllAuditRecords()
        guard !records.isEmpty else { return }

        let entries  = (try? db.fetchActiveEntries()) ?? []
        let entryMap = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })

        issues = records.compactMap { record -> PasswordIssue? in
            guard let entry = entryMap[record.entryID] else { return nil }
            return PasswordIssue(
                entryID:           record.entryID,
                entryName:         entry.name,
                username:          entry.username,
                strength:          record.strength,
                isWeak:            record.isWeak,
                isReused:          record.isReused,
                isOutdated:        record.isOutdated,
                daysSinceRotation: record.daysSinceRotation,
                reusedWith:        record.reusedWith,
                hibpBreachCount:   record.hibpBreachCount,
                hibpCheckedAt:     record.hibpCheckedAt
            )
        }.sorted {
            if $0.hasAnyIssue != $1.hasAnyIssue { return $0.hasAnyIssue }
            return $0.entryName.localizedCaseInsensitiveCompare($1.entryName) == .orderedAscending
        }

        lastAuditedAt = records.map(\.auditedAt).max()
    }

    // MARK: - Private: interactive background refresh

    private func startBackgroundRefresh() {
        guard !isRefreshing else { return }
        isRefreshing = true

        let db = DatabaseManager.shared
        guard let key     = MasterPasswordManager.shared.key,
              let vaultID = db.vaultID,
              let entries = try? db.fetchActiveEntries().filter({ $0.entryType == .login })
        else {
            isLoading    = false
            isRefreshing = false
            return
        }
        let rotationDates   = db.fetchLatestPasswordChangeDates()
        let capturedVaultID = vaultID

        refreshTask = Task.detached(priority: .utility) { [weak self] in
            do {
                let result = try buildPasswordIssues(
                    entries: entries, key: key,
                    vaultID: vaultID, rotationDates: rotationDates
                )
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    guard DatabaseManager.shared.vaultID == capturedVaultID else {
                        self.isLoading    = false
                        self.isRefreshing = false
                        return
                    }
                    // Persist first, then reload from DB so HIBP columns are included
                    PasswordHealthViewModel.persistAuditRecordsStatic(result)
                    self.loadFromDB()
                    self.isLoading     = false
                    self.isRefreshing  = false
                    self.lastAuditedAt = Date()
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.errorMessage  = error.localizedDescription
                    self?.isLoading     = false
                    self?.isRefreshing  = false
                }
            }
        }
    }

    // MARK: - DB persistence

    static func persistAuditRecordsStatic(_ issues: [PasswordIssue]) {
        let now = Date()
        let records = issues.map { issue in
            AuditRecord(
                entryID:           issue.entryID,
                isWeak:            issue.isWeak,
                isReused:          issue.isReused,
                isOutdated:        issue.isOutdated,
                strengthRaw:       issue.strength?.rawValue,
                daysSinceRotation: issue.daysSinceRotation,
                reuseCount:        issue.reusedWith.count,
                reusedEntryIDs:    issue.reusedWith.map { $0.id },
                reusedEntryNames:  issue.reusedWith.map { $0.name },
                auditedAt:         now
            )
        }
        try? DatabaseManager.shared.upsertAuditRecords(records)
        NotificationCenter.default.post(name: .passwordAuditDidUpdate, object: nil)
    }

    func persistAuditRecords(_ issues: [PasswordIssue]) {
        Self.persistAuditRecordsStatic(issues)
    }

    // MARK: - HIBP bulk check
    //
    // The actual scan now runs on BreachCheckService.shared (an app-level singleton), not a
    // Task owned by this view model — this view model is a view-owned @StateObject, deallocated
    // whenever PasswordHealthView closes, which previously cancelled an in-progress scan along
    // with it (reported live 2026-09-04; only the explicit Stop action should cancel it). The
    // view observes BreachCheckService.shared directly for isChecking/progress/total instead of
    // mirroring them here, so reopening Password Health mid-scan shows live progress again.

    func checkAllBreaches() {
        let db = DatabaseManager.shared
        guard let allEntries = try? db.fetchActiveEntries() else { return }
        let entryMap = Dictionary(uniqueKeysWithValues: allEntries.map { ($0.id, $0) })

        // Gather entries that need checking (never checked, or stale)
        let candidates: [(entryID: UUID, entryName: String, encryptedPwd: String)] = issues.compactMap { issue in
            guard !HIBPService.isFresh(checkedAt: issue.hibpCheckedAt),
                  let entry = entryMap[issue.entryID],
                  let blob  = entry.encryptedPassword
            else { return nil }
            return (issue.entryID, issue.entryName, blob)
        }

        BreachCheckService.shared.checkAllBreaches(candidates: candidates) { [weak self] entryID, count in
            guard let self else { return }
            if let i = self.issues.firstIndex(where: { $0.entryID == entryID }) {
                self.issues[i].hibpBreachCount = count
                self.issues[i].hibpCheckedAt   = Date()
            }
        }
    }
}
