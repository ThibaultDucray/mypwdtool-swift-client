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

    // HIBP bulk check
    @Published var isCheckingBreaches: Bool = false
    @Published var breachCheckProgress: Int = 0   // entries checked so far
    @Published var breachCheckTotal: Int = 0
    private var breachCheckTask: Task<Void, Never>?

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
    }

    func persistAuditRecords(_ issues: [PasswordIssue]) {
        Self.persistAuditRecordsStatic(issues)
    }

    // MARK: - HIBP bulk check

    func checkAllBreaches() {
        guard !isCheckingBreaches else {
            breachCheckTask?.cancel()
            isCheckingBreaches = false
            return
        }

        let db = DatabaseManager.shared
        guard let key    = MasterPasswordManager.shared.key,
              let vaultID = db.vaultID,
              let allEntries = try? db.fetchActiveEntries() else { return }

        // Build entry lookup once — O(1) per issue
        let entryMap = Dictionary(uniqueKeysWithValues: allEntries.map { ($0.id, $0) })

        // Gather entries that need checking (never checked, or stale)
        let candidates: [(entryID: UUID, entryName: String, encryptedPwd: String)] = issues.compactMap { issue in
            guard !HIBPService.isFresh(checkedAt: issue.hibpCheckedAt),
                  let entry = entryMap[issue.entryID],
                  let blob  = entry.encryptedPassword
            else { return nil }
            return (issue.entryID, issue.entryName, blob)
        }

        guard !candidates.isEmpty else { return }

        isCheckingBreaches  = true
        breachCheckProgress = 0
        breachCheckTotal    = candidates.count

        // Capture immutable values for the detached task
        let capturedKey     = key
        let capturedVaultID = vaultID

        breachCheckTask = Task.detached(priority: .utility) { [weak self] in
            for (idx, candidate) in candidates.enumerated() {
                guard !Task.isCancelled else { break }

                let aad = CryptoManager.aad(vaultID: capturedVaultID,
                                            entryID: candidate.entryID,
                                            fieldName: "password")
                guard let plain = try? CryptoManager.decrypt(candidate.encryptedPwd,
                                                              key: capturedKey, aad: aad) else {
                    // Only update progress every 5 entries to avoid toolbar churn
                    if idx % 5 == 0 {
                        let progress = idx + 1
                        await MainActor.run { [weak self] in self?.breachCheckProgress = progress }
                    }
                    continue
                }

                let count: Int
                do {
                    count = try await HIBPService.checkPassword(plain)
                } catch {
                    // Network error — skip this entry, keep going
                    count = 0
                }

                let finalCount = count
                let entryID    = candidate.entryID
                let entryName  = candidate.entryName
                let isLast     = idx == candidates.count - 1
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    DatabaseManager.shared.saveHIBPResult(for: entryID, breachCount: finalCount)
                    if let i = self.issues.firstIndex(where: { $0.entryID == entryID }) {
                        self.issues[i].hibpBreachCount = finalCount
                        self.issues[i].hibpCheckedAt   = Date()
                    }
                    if finalCount > 0 {
                        SecurityEventLogger.shared.log(.breachedPasswordFound, detail: entryName)
                    }
                    // Throttle UI updates: publish progress every 5 entries or on last one
                    if idx % 5 == 0 || isLast {
                        self.breachCheckProgress = idx + 1
                    }
                }

                // 700 ms between requests — HIBP rate limit is ~1.5 req/s
                try? await Task.sleep(for: .milliseconds(700))
            }

            await MainActor.run { [weak self] in
                self?.isCheckingBreaches = false
            }
        }
    }
}
