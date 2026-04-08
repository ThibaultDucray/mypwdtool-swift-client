import Foundation

// MARK: - SecurityEventLogger

/// Logs security events to the local (encrypted) database.
/// Never syncs, never exports in cleartext.
/// Nonisolated — safe to call from any synchronous context.
final class SecurityEventLogger {

    static let shared = SecurityEventLogger()
    private init() {}

    private let db = DatabaseManager.shared
    private var prunedThisSession = false

    // MARK: - Public

    func log(_ type: SecurityEventType, detail: String? = nil) {
        guard db.isOpen else { return }

        // Prune once per session on the first event logged
        if !prunedThisSession {
            prunedThisSession = true
            try? db.pruneSecurityEvents(maxCount: 500, maxAgeDays: 30)
        }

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
        try? db.insertSecurityEvent(event)
    }
}
