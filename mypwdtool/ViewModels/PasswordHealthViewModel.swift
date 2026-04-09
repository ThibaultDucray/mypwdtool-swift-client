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

    @Published var issues:       [PasswordIssue] = []
    @Published var isLoading:    Bool = false
    @Published var errorMessage: String? = nil

    // MARK: Derived lists

    var weakEntries:    [PasswordIssue] { issues.filter { $0.isWeak    } }
    var reusedEntries:  [PasswordIssue] { issues.filter { $0.isReused  } }
    var outdatedEntries:[PasswordIssue] { issues.filter { $0.isOutdated} }

    /// Count of distinct entries that have at least one issue.
    var affectedCount: Int { issues.filter { $0.hasAnyIssue }.count }

    /// 0–100 health score: 100 = no issues, decreases by the share of affected entries.
    var healthScore: Int {
        guard !issues.isEmpty else { return 100 }
        let ratio = Double(affectedCount) / Double(issues.count)
        return max(0, Int((1.0 - ratio) * 100))
    }

    // MARK: - Load

    func load() {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil

        Task {
            do {
                let result = try await buildIssues()
                self.issues    = result
                self.isLoading = false
                self.persistAuditRecords(result)
            } catch {
                self.errorMessage = error.localizedDescription
                self.isLoading    = false
            }
        }
    }

    // MARK: - Background re-audit (called after entry save/delete)

    /// Runs a full re-audit in the background and persists results to DB without updating any UI.
    static func runInBackground() {
        Task { @MainActor in
            let vm = PasswordHealthViewModel()
            guard let result = try? await vm.buildIssues() else { return }
            vm.persistAuditRecords(result)
        }
    }

    // MARK: - Private

    private static let outdatedDays = 365

    func buildIssues() async throws -> [PasswordIssue] {
        let db = DatabaseManager.shared
        guard let key     = MasterPasswordManager.shared.key else { return [] }
        guard let vaultID = db.vaultID                        else { return [] }

        // Only login entries can have passwords to audit
        let entries = try db.fetchAllEntries().filter { $0.entryType == .login }

        // — Decrypt all passwords in one pass —
        var decrypted: [(entry: Entry, plain: String?)] = []
        for entry in entries {
            var plain: String? = nil
            if let blob = entry.encryptedPassword {
                let aad = CryptoManager.aad(vaultID: vaultID, entryID: entry.id, fieldName: "password")
                plain = try? CryptoManager.decrypt(blob, key: key, aad: aad)
            }
            decrypted.append((entry, plain))
        }

        // — Duplicate detection: group by plaintext password value —
        var passwordToEntries: [String: [(id: UUID, name: String)]] = [:]
        for pair in decrypted {
            guard let p = pair.plain else { continue }
            passwordToEntries[p, default: []].append((id: pair.entry.id, name: pair.entry.name))
        }
        let reusedPasswords = Set(passwordToEntries.filter { $0.value.count > 1 }.keys)

        // — Build issues —
        var result: [PasswordIssue] = []
        let now = Date()
        let calendar = Calendar.current

        for pair in decrypted {
            let entry = pair.entry
            let plain = pair.plain

            // Strength
            let strength = plain.flatMap { PasswordStrength.score($0) }
            let isWeak   = strength.map { $0 < PasswordStrength.auditThreshold } ?? false

            // Reuse
            let isReused = plain.map { reusedPasswords.contains($0) } ?? false
            let reusedWith: [(id: UUID, name: String)]
            if let p = plain, let group = passwordToEntries[p], group.count > 1 {
                reusedWith = group.filter { $0.id != entry.id }
            } else {
                reusedWith = []
            }

            // Rotation age: find when the current password was last set
            let rotationDate = passwordRotationDate(for: entry)
            let daysSince    = rotationDate.map {
                calendar.dateComponents([.day], from: $0, to: now).day ?? 0
            }
            let isOutdated = daysSince.map { $0 > Self.outdatedDays } ?? false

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

        // Sort: entries with issues first, then by name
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
                entryID:            issue.entryID,
                isWeak:             issue.isWeak,
                isReused:           issue.isReused,
                isOutdated:         issue.isOutdated,
                strengthRaw:        issue.strength?.rawValue,
                daysSinceRotation:  issue.daysSinceRotation,
                reuseCount:         issue.reusedWith.count,
                reusedEntryIDs:     issue.reusedWith.map { $0.id },
                reusedEntryNames:   issue.reusedWith.map { $0.name },
                auditedAt:          now
            )
        }
        try? DatabaseManager.shared.upsertAuditRecords(records)
    }

    /// Returns the date from which the current password has been in use.
    /// = most recent history entry's changedAt (= when the previous pwd was replaced)
    /// = entry.createdAt if no history exists.
    private func passwordRotationDate(for entry: Entry) -> Date? {
        guard entry.encryptedPassword != nil else { return nil }
        let history = (try? DatabaseManager.shared.fetchPasswordHistory(for: entry.id)) ?? []
        if let latest = history.max(by: { $0.changedAt < $1.changedAt }) {
            return latest.changedAt
        }
        return entry.createdAt
    }
}
