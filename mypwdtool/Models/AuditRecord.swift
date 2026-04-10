import Foundation

/// Lightweight audit result that mirrors one row in the `password_audit` DB table.
/// Produced by the full audit pass in `PasswordHealthViewModel` and consumed by
/// `EntryDetailViewModel` for the per-entry health badge in the detail form.
struct AuditRecord {
    let entryID: UUID
    let isWeak: Bool
    let isReused: Bool
    let isOutdated: Bool
    let strengthRaw: Int?           // nil = no password / not a login entry
    let daysSinceRotation: Int?     // nil = cannot determine
    let reuseCount: Int             // 0 = not reused
    let reusedEntryIDs: [UUID]      // other entries sharing the same password
    let reusedEntryNames: [String]  // parallel array to reusedEntryIDs
    let auditedAt: Date
    var hibpBreachCount: Int?       // nil = never checked; 0 = clean; >0 = breached
    var hibpCheckedAt: Date?        // timestamp of last HIBP check

    var strength: PasswordStrength? { strengthRaw.flatMap { PasswordStrength(rawValue: $0) } }
    var isBreached: Bool { (hibpBreachCount ?? 0) > 0 }
    var hasAnyIssue: Bool { isWeak || isReused || isOutdated || isBreached }

    /// Convenience zip of ID+name pairs for display.
    var reusedWith: [(id: UUID, name: String)] { Array(zip(reusedEntryIDs, reusedEntryNames)) }
}
