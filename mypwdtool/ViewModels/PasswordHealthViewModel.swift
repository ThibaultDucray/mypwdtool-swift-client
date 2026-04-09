import Foundation
import Combine

// MARK: - PasswordIssue

struct PasswordIssue: Identifiable {
    var id: UUID { entryID }
    let entryID:   UUID
    let entryName: String
    let username:  String?
    let strength:  PasswordStrength?   // nil = no password set
    let isWeak:    Bool
    let isReused:  Bool
    let isOutdated: Bool
    let daysSinceRotation: Int?        // nil = cannot determine
    let reusedWith: [(id: UUID, name: String)]  // other entries sharing the same password

    var hasAnyIssue: Bool { isWeak || isReused || isOutdated }
}

// MARK: - PasswordHealthViewModel

@MainActor
final class PasswordHealthViewModel: ObservableObject {

    @Published var issues:        [PasswordIssue] = []
    @Published var isLoading:     Bool = false   // true only when no cached data at all
    @Published var isRefreshing:  Bool = false   // true during background refresh
    @Published var errorMessage:  String? = nil
    @Published var lastAuditedAt: Date? = nil

    // MARK: Derived lists

    var weakEntries:    [PasswordIssue] { issues.filter { $0.isWeak    } }
    var reusedEntries:  [PasswordIssue] { issues.filter { $0.isReused  } }
    var outdatedEntries:[PasswordIssue] { issues.filter { $0.isOutdated} }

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
        // Show full-screen spinner only when we have nothing to display yet
        if issues.isEmpty { isLoading = true }
        startBackgroundRefresh()
    }

    // MARK: - Background re-audit (debounced, event-driven)

    private static var pendingAuditTask: Task<Void, Never>? = nil

    /// Call this after any vault mutation (entry save/delete, CSV/backup import, sync apply).
    /// Concurrent calls within 500 ms are coalesced — safe to call from tight loops such
    /// as bulk sync where dozens of upserts arrive in quick succession.
    static func runInBackground() {
        pendingAuditTask?.cancel()
        pendingAuditTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            let vm = PasswordHealthViewModel()
            do {
                let result = try await vm.buildIssues()
                vm.persistAuditRecords(result)
            } catch {
                // Silent failure — next explicit load will retry
                print("[Audit] background refresh failed: \(error)")
            }
        }
    }

    // MARK: - Private: load from DB

    private func loadFromDB() {
        let db = DatabaseManager.shared
        guard db.isOpen else { return }
        let records   = db.fetchAllAuditRecords()
        guard !records.isEmpty else { return }

        let entries   = (try? db.fetchAllEntries()) ?? []
        let entryMap  = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })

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
                reusedWith:        record.reusedWith
            )
        }.sorted {
            if $0.hasAnyIssue != $1.hasAnyIssue { return $0.hasAnyIssue }
            return $0.entryName.localizedCaseInsensitiveCompare($1.entryName) == .orderedAscending
        }

        lastAuditedAt = records.map(\.auditedAt).max()
    }

    // MARK: - Private: background refresh

    private func startBackgroundRefresh() {
        guard !isRefreshing else { return }
        isRefreshing = true
        Task {
            do {
                let result = try await buildIssues()
                self.issues       = result
                self.isLoading    = false
                self.isRefreshing = false
                self.lastAuditedAt = Date()
                self.persistAuditRecords(result)
            } catch {
                self.errorMessage  = error.localizedDescription
                self.isLoading     = false
                self.isRefreshing  = false
            }
        }
    }

    // MARK: - Core audit

    func buildIssues() async throws -> [PasswordIssue] {
        let db = DatabaseManager.shared
        guard let key     = MasterPasswordManager.shared.key else { return [] }
        guard let vaultID = db.vaultID                        else { return [] }

        let entries = try db.fetchAllEntries().filter { $0.entryType == .login }

        var decrypted: [(entry: Entry, plain: String?)] = []
        for entry in entries {
            var plain: String? = nil
            if let blob = entry.encryptedPassword {
                let aad = CryptoManager.aad(vaultID: vaultID, entryID: entry.id, fieldName: "password")
                plain = try? CryptoManager.decrypt(blob, key: key, aad: aad)
            }
            decrypted.append((entry, plain))
        }

        var passwordToEntries: [String: [(id: UUID, name: String)]] = [:]
        for pair in decrypted {
            guard let p = pair.plain else { continue }
            passwordToEntries[p, default: []].append((id: pair.entry.id, name: pair.entry.name))
        }
        let reusedPasswords = Set(passwordToEntries.filter { $0.value.count > 1 }.keys)

        var result: [PasswordIssue] = []
        let now = Date()
        let calendar = Calendar.current

        for pair in decrypted {
            let entry = pair.entry
            let plain = pair.plain

            let strength = plain.flatMap { PasswordStrength.score($0) }
            let isWeak   = strength.map { $0 < PasswordStrength.auditThreshold } ?? false
            let isReused = plain.map { reusedPasswords.contains($0) } ?? false
            let reusedWith: [(id: UUID, name: String)]
            if let p = plain, let group = passwordToEntries[p], group.count > 1 {
                reusedWith = group.filter { $0.id != entry.id }
            } else {
                reusedWith = []
            }

            let rotationDate = passwordRotationDate(for: entry)
            let daysSince    = rotationDate.map {
                calendar.dateComponents([.day], from: $0, to: now).day ?? 0
            }
            let isOutdated = daysSince.map { $0 > 365 } ?? false

            result.append(PasswordIssue(
                entryID:           entry.id,
                entryName:         entry.name,
                username:          entry.username,
                strength:          strength,
                isWeak:            isWeak,
                isReused:          isReused,
                isOutdated:        isOutdated,
                daysSinceRotation: daysSince,
                reusedWith:        reusedWith
            ))
        }

        return result.sorted {
            if $0.hasAnyIssue != $1.hasAnyIssue { return $0.hasAnyIssue }
            return $0.entryName.localizedCaseInsensitiveCompare($1.entryName) == .orderedAscending
        }
    }

    // MARK: - DB persistence

    func persistAuditRecords(_ issues: [PasswordIssue]) {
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

    private func passwordRotationDate(for entry: Entry) -> Date? {
        guard entry.encryptedPassword != nil else { return nil }
        let history = (try? DatabaseManager.shared.fetchPasswordHistory(for: entry.id)) ?? []
        if let latest = history.max(by: { $0.changedAt < $1.changedAt }) {
            return latest.changedAt
        }
        return entry.createdAt
    }
}
