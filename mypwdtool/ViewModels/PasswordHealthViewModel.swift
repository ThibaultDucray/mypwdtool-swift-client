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

    func load() {
        errorMessage = nil
        loadFromDB()
        if issues.isEmpty { isLoading = true }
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
            guard let key     = MasterPasswordManager.shared.key,
                  let vaultID = db.vaultID,
                  let entries = try? db.fetchAllEntries().filter({ $0.entryType == .login })
            else { return }
            let rotationDates = db.fetchLatestPasswordChangeDates()

            Task.detached(priority: .utility) {
                do {
                    let result = try buildPasswordIssues(
                        entries: entries, key: key,
                        vaultID: vaultID, rotationDates: rotationDates
                    )
                    await MainActor.run {
                        PasswordHealthViewModel.persistAuditRecordsStatic(result)
                    }
                } catch {
                    print("[Audit] background task failed: \(error)")
                }
            }
        }
    }

    // MARK: - Private: load from DB (main actor, fast)

    private func loadFromDB() {
        let db = DatabaseManager.shared
        guard db.isOpen else { return }
        let records = db.fetchAllAuditRecords()
        guard !records.isEmpty else { return }

        let entries  = (try? db.fetchAllEntries()) ?? []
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
              let entries = try? db.fetchAllEntries().filter({ $0.entryType == .login })
        else {
            isLoading    = false
            isRefreshing = false
            return
        }
        let rotationDates = db.fetchLatestPasswordChangeDates()

        Task.detached(priority: .utility) { [weak self] in
            do {
                let result = try buildPasswordIssues(
                    entries: entries, key: key,
                    vaultID: vaultID, rotationDates: rotationDates
                )
                await MainActor.run { [weak self] in
                    self?.issues        = result
                    self?.isLoading     = false
                    self?.isRefreshing  = false
                    self?.lastAuditedAt = Date()
                    PasswordHealthViewModel.persistAuditRecordsStatic(result)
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
              let allEntries = try? db.fetchAllEntries() else { return }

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
                        await MainActor.run { self?.breachCheckProgress = idx + 1 }
                    }
                    continue
                }

                var count = 0
                do {
                    count = try await HIBPService.checkPassword(plain)
                } catch {
                    // Network error — skip this entry, keep going
                }

                await MainActor.run { [weak self] in
                    guard let self else { return }
                    DatabaseManager.shared.saveHIBPResult(for: candidate.entryID, breachCount: count)
                    if let i = self.issues.firstIndex(where: { $0.entryID == candidate.entryID }) {
                        self.issues[i].hibpBreachCount = count
                        self.issues[i].hibpCheckedAt   = Date()
                    }
                    if count > 0 {
                        SecurityEventLogger.shared.log(.breachedPasswordFound,
                                                       detail: candidate.entryName)
                    }
                    // Throttle UI updates: publish progress every 5 entries or on last one
                    if idx % 5 == 0 || idx == candidates.count - 1 {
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
