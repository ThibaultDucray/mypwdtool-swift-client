import Foundation
import CryptoKit

// MARK: - PasswordIssue

struct PasswordIssue: Identifiable, Sendable {
    var id: UUID { entryID }
    let entryID:   UUID
    let entryName: String
    let username:  String?
    let strength:  PasswordStrength?
    let isWeak:    Bool
    let isReused:  Bool
    let isOutdated: Bool
    let daysSinceRotation: Int?
    let reusedWith: [(id: UUID, name: String)]

    var hibpBreachCount: Int? = nil     // nil = never checked; populated from DB on load
    var hibpCheckedAt:   Date? = nil

    var isBreached: Bool { (hibpBreachCount ?? 0) > 0 }
    nonisolated var hasAnyIssue: Bool { isWeak || isReused || isOutdated || (hibpBreachCount ?? 0) > 0 }
}

// MARK: - buildPasswordIssues

/// Pure CPU function — no actor isolation, safe to call from any thread.
/// Decrypts all passwords and returns annotated audit results. No DB access.
nonisolated func buildPasswordIssues(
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
        let daysSince    = calendar.dateComponents([.day], from: rotationDate, to: now).day ?? 0
        let isOutdated   = daysSince > 365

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
