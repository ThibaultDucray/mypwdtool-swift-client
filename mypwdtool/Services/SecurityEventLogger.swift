import Foundation

// MARK: - SecurityEventLogger

/// Logs security events to the local (encrypted) database.
/// Never syncs, never exports in cleartext.
/// When the DB is read-only (AutoFill extensions), events are buffered in
/// AppGroup.defaults and flushed the next time the main app unlocks.
/// Nonisolated — safe to call from any synchronous context.
final class SecurityEventLogger {

    static let shared = SecurityEventLogger()
    private init() {}

    private let db = DatabaseManager.shared
    private var prunedThisSession = false

    private static let pendingKey = "pending_security_events"

    // MARK: - Public

    func log(_ type: SecurityEventType, detail: String? = nil) {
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

        // Read device name directly from UserDefaults to avoid a SyncStore dependency
        // (this file is also compiled into AutoFill extension targets).
        let rawName = UserDefaults.standard.string(forKey: "sync_device_name") ?? ""
        let deviceName: String? = rawName.isEmpty ? nil : rawName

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
