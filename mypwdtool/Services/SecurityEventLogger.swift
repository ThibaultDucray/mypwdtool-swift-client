import Foundation

// MARK: - SecurityEventLogger

/// Logs security events to the local (encrypted) database.
/// Never syncs, never exports in cleartext.
/// When the DB is read-only (AutoFill extensions), events are buffered in
/// AppGroup.defaults and flushed the next time the main app unlocks.
/// `@MainActor` (2026-07-29, following DatabaseManager's own — see its doc comment): every
/// method here touches `DatabaseManager.shared`, so it inherits the same requirement. This is
/// each *process's own* main actor, not a cross-process concept — the Safari/AutoFill extension
/// targets are separate processes with their own main thread, and their own callers (mainly
/// UI-driven, e.g. CredentialProviderViewController) are expected to already be on it, same as
/// the main app's SwiftUI views are on theirs.
@MainActor
final class SecurityEventLogger {

    static let shared = SecurityEventLogger()
    private init() {}

    private let db = DatabaseManager.shared
    private var prunedThisSession = false

    private static let pendingKey = "pending_security_events"

    // MARK: - Public

    /// Logs a security event.
    /// - Parameters:
    ///   - type: The event type.
    ///   - detail: Human-readable detail string (encrypted at rest when DEK is available).
    ///   - fromDevice: Override the device name — pass the remote sender's name for sync-originated events.
    ///                 When nil the local device name (stored in UserDefaults by SyncStore) is used.
    func log(_ type: SecurityEventType, detail: String? = nil, fromDevice: String? = nil) {
        guard db.isOpen else { return }

        let eventID    = UUID()
        let vaultID    = db.vaultID
        let key        = MasterPasswordManager.shared.key

        var encryptedDetail: String? = nil
        var plaintextDetail: String? = detail

        // Encrypt detail with DEK when available
        if let detail, let key, let vaultID {
            let aad = CryptoManager.aad(vaultID: vaultID, entryID: eventID,
                                        fieldName: "security_event")
            if let enc = try? CryptoManager.encrypt(detail, key: key, aad: aad) {
                encryptedDetail = enc
                plaintextDetail = nil
            }
        }

        // Use the override when provided (remote sync events), otherwise fall back to
        // the local device name stored in UserDefaults by SyncStore.
        let deviceName: String?
        if let fromDevice, !fromDevice.isEmpty {
            deviceName = fromDevice
        } else {
            let rawName = UserDefaults.standard.string(forKey: "sync_device_name") ?? ""
            deviceName = rawName.isEmpty ? nil : rawName
        }

        let event = SecurityEvent(
            id: eventID,
            type: type,
            occurredAt: Date(),
            deviceName: deviceName,
            detail: plaintextDetail,
            encryptedDetail: encryptedDetail
        )

        if db.isReadOnly {
            buffer(event)
        } else {
            // Prune once per session on the first writable event logged
            if !prunedThisSession {
                prunedThisSession = true
                try? db.pruneSecurityEvents(maxCount: 500, maxAgeDays: 30)
            }
            try? db.insertSecurityEvent(event)
        }
    }

    /// Called by MasterPasswordManager after a successful unlock so that events
    /// buffered by AutoFill extensions are written to the now-writable database.
    func flushPendingEvents() {
        guard !db.isReadOnly else { return }
        let defaults = AppGroup.defaults
        guard let raw = defaults.array(forKey: Self.pendingKey) as? [[String: Any]],
              !raw.isEmpty else { return }

        // Prune once if not already done
        if !prunedThisSession {
            prunedThisSession = true
            try? db.pruneSecurityEvents(maxCount: 500, maxAgeDays: 30)
        }

        for dict in raw {
            if let event = SecurityEvent.fromDict(dict) {
                try? db.insertSecurityEvent(event)
            }
        }
        defaults.removeObject(forKey: Self.pendingKey)
    }

    // MARK: - Private

    private func buffer(_ event: SecurityEvent) {
        let defaults = AppGroup.defaults
        var pending = (defaults.array(forKey: Self.pendingKey) as? [[String: Any]]) ?? []
        pending.append(event.toDict())
        // Keep at most 100 buffered events (extensions don't generate many)
        if pending.count > 100 { pending = Array(pending.suffix(100)) }
        defaults.set(pending, forKey: Self.pendingKey)
    }
}
