import Foundation
import Combine
import CryptoKit

// MARK: - PasswordIssue

struct PasswordIssue: Identifiable, Sendable {
    var id: UUID { entryID }
    let entryID:   UUID
    let entryName: String
    let username:  String?
    let strength:  PasswordStrength?   // nil = no password set
    let isWeak:    Bool
    let isReused:  Bool
    let isOutdated: Bool
    let daysSinceRotation: Int?
    let reusedWith: [(id: UUID, name: String)]

    var hasAnyIssue: Bool { isWeak || isReused || isOutdated }
}

// MARK: - Audit engine (top-level, no actor isolation)

/// Pure CPU function — safe to call from any thread.
/// Decrypts all passwords and returns annotated issues. No DB access.
func buildPasswordIssues(
    entries: [Entry],
    key: SymmetricKey,
    vaultID: UUID,
    rotationDates: [UUID: Date]
) throws -> [PasswordIssue] {

    // 1. Decrypt all passwords
    var decrypted: [(entry: Entry, plain: String?)] = []
    for entry in entries {
        var plain: String? = nil
        if let blob = entry.encryptedPassword {
            let aad = CryptoManager.aad(vaultID: vaultID, entryID: entry.id, fieldName: "password")
            plain = try? CryptoManager.decrypt(blob, key: key, aad: aad)
        }
        decrypted.append((entry, plain))
    }

    // 2. Build reuse map
    var passwordToEntries: [String: [(id: UUID, name: String)]] = [:]
    for pair in decrypted {
        guard let p = pair.plain else { continue }
        passwordToEntries[p, default: []].append((id: pair.entry.id, name: pair.entry.name))
    }
    let reusedPasswords = Set(passwordToEntries.filter { $0.value.count > 1 }.keys)

    // 3. Build issues
    var result: [PasswordIssue] = []
    let now      = Date()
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

        let rotationDate = rotationDates[entry.id] ?? entry.createdAt
        let daysSince = calendar.dateComponents([.day], from: rotationDate, to: now).day ?? 0
        let isOutdated = daysSince > 365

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

// MARK: - PasswordHealthViewModel

@MainActor
final class PasswordHealthViewModel: ObservableObject {

    @Published var issues:        [PasswordIssue] = []
    @Published var isLoading:     Bool = false
    @Published var isRefreshing:  Bool = false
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
                reusedWith:        record.reusedWith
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
}
