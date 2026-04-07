import Foundation
import Security

// MARK: - SyncStore

final class SyncStore {

    static let shared = SyncStore()

    private let defaults = UserDefaults.standard
    private let keychainService = "com.thibaultducray.mypwdtool.sync"

    private init() {}

    // MARK: - UserDefaults keys

    private enum Keys {
        static let isEnabled       = "sync_enabled"
        static let serverURL       = "sync_server_url"
        static let streamId        = "sync_stream_id"
        static let deviceId        = "sync_device_id"
        static let inboxId         = "sync_inbox_id"
        static let deviceName      = "sync_device_name"
        static let peers           = "sync_peers"
        static let cursor          = "sync_cursor"
        static let senderCounter   = "sync_sender_counter"
        static let appliedEvents   = "sync_applied_events"
        static let lastSyncAt      = "sync_last_sync_at"
    }

    // MARK: - Non-sensitive (UserDefaults)

    var isEnabled: Bool {
        get { defaults.bool(forKey: Keys.isEnabled) }
        set { defaults.set(newValue, forKey: Keys.isEnabled) }
    }

    var serverURL: String {
        get {
#if DEVSERVER
            return "http://localhost:8080/relay/v3"
#else
            return "https://relay.tducray.fr/relay/v3"
#endif
        }
        set { }
        //get { defaults.string(forKey: Keys.serverURL) ?? "" }
        //set { defaults.set(newValue, forKey: Keys.serverURL) }
    }

    var streamId: String {
        get { defaults.string(forKey: Keys.streamId) ?? "" }
        set { defaults.set(newValue, forKey: Keys.streamId) }
    }

    var deviceId: String {
        get { defaults.string(forKey: Keys.deviceId) ?? "" }
        set { defaults.set(newValue, forKey: Keys.deviceId) }
    }

    var inboxId: String {
        get { defaults.string(forKey: Keys.inboxId) ?? "" }
        set { defaults.set(newValue, forKey: Keys.inboxId) }
    }

    var deviceName: String {
        get { defaults.string(forKey: Keys.deviceName) ?? "" }
        set { defaults.set(newValue, forKey: Keys.deviceName) }
    }

    var peers: [SyncPeer] {
        get {
            guard let data = defaults.data(forKey: Keys.peers) else { return [] }
            return (try? JSONDecoder().decode([SyncPeer].self, from: data)) ?? []
        }
        set {
            let data = try? JSONEncoder().encode(newValue)
            defaults.set(data, forKey: Keys.peers)
        }
    }

    var cursor: String {
        get { defaults.string(forKey: Keys.cursor) ?? "" }
        set { defaults.set(newValue, forKey: Keys.cursor) }
    }

    var senderCounter: Int {
        get { defaults.integer(forKey: Keys.senderCounter) }
        set { defaults.set(newValue, forKey: Keys.senderCounter) }
    }

    var lastSyncAt: Date? {
        let interval = defaults.double(forKey: Keys.lastSyncAt)
        guard interval > 0 else { return nil }
        return Date(timeIntervalSince1970: interval)
    }

    func setLastSyncAt(_ date: Date) {
        defaults.set(date.timeIntervalSince1970, forKey: Keys.lastSyncAt)
    }

    // MARK: - Applied event IDs (anti-replay)

    private var _appliedEvents: [String]? = nil

    private func loadAppliedEvents() -> [String] {
        if let cached = _appliedEvents { return cached }
        guard let data = defaults.data(forKey: Keys.appliedEvents) else {
            _appliedEvents = []
            return []
        }
        let events = (try? JSONDecoder().decode([String].self, from: data)) ?? []
        _appliedEvents = events
        return events
    }

    private func persistAppliedEvents(_ events: [String]) {
        _appliedEvents = events
        let data = try? JSONEncoder().encode(events)
        defaults.set(data, forKey: Keys.appliedEvents)
    }

    func hasApplied(eventId: String) -> Bool {
        loadAppliedEvents().contains(eventId)
    }

    func markApplied(eventId: String) {
        var events = loadAppliedEvents()
        guard !events.contains(eventId) else { return }
        events.append(eventId)
        // Cap at 10000
        if events.count > 10000 {
            events = Array(events.suffix(10000))
        }
        persistAppliedEvents(events)
    }

    // MARK: - Counter

    /// Increment and return the sender counter (monotonically increasing).
    func nextCounter() -> Int {
        let next = senderCounter + 1
        senderCounter = next
        return next
    }

    // MARK: - Keychain (sensitive)

    private enum KeychainAccount {
        static let sendToken = "send_token"
        static let recvToken = "recv_token"
        static let sgk       = "sgk"
    }

    var sendToken: String? {
        get { keychainReadString(account: KeychainAccount.sendToken) }
        set {
            if let v = newValue {
                keychainWriteString(v, account: KeychainAccount.sendToken)
            } else {
                keychainDelete(account: KeychainAccount.sendToken)
            }
        }
    }

    var recvToken: String? {
        get { keychainReadString(account: KeychainAccount.recvToken) }
        set {
            if let v = newValue {
                keychainWriteString(v, account: KeychainAccount.recvToken)
            } else {
                keychainDelete(account: KeychainAccount.recvToken)
            }
        }
    }

    var sgk: Data? {
        get { keychainReadData(account: KeychainAccount.sgk) }
        set {
            if let v = newValue {
                keychainWriteData(v, account: KeychainAccount.sgk)
            } else {
                keychainDelete(account: KeychainAccount.sgk)
            }
        }
    }

    // MARK: - Computed: isConfigured

    var isConfigured: Bool {
        isEnabled
            && !serverURL.isEmpty
            && !streamId.isEmpty
            && !deviceId.isEmpty
            && !inboxId.isEmpty
            && sendToken != nil
            && recvToken != nil
            && sgk != nil
    }

    // MARK: - Clear all sync data

    func clearAll() {
        isEnabled = false
        defaults.removeObject(forKey: Keys.serverURL)
        defaults.removeObject(forKey: Keys.streamId)
        defaults.removeObject(forKey: Keys.deviceId)
        defaults.removeObject(forKey: Keys.inboxId)
        defaults.removeObject(forKey: Keys.deviceName)
        defaults.removeObject(forKey: Keys.peers)
        defaults.removeObject(forKey: Keys.cursor)
        defaults.removeObject(forKey: Keys.senderCounter)
        defaults.removeObject(forKey: Keys.appliedEvents)
        defaults.removeObject(forKey: Keys.lastSyncAt)
        _appliedEvents = nil
        sendToken = nil
        recvToken = nil
        sgk = nil
    }

    // MARK: - Keychain helpers

    private func keychainQuery(account: String) -> [String: Any] {
        let query: [String: Any] = [
            kSecClass as String:            kSecClassGenericPassword,
            kSecAttrService as String:      keychainService,
            kSecAttrAccount as String:      account,
            kSecAttrAccessGroup as String:  AppGroup.suiteName,
            kSecAttrAccessible as String:   kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        return query
    }

    private func keychainReadData(account: String) -> Data? {
        var query = keychainQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    private func keychainReadString(account: String) -> String? {
        guard let data = keychainReadData(account: account) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func keychainWriteData(_ data: Data, account: String) {
        var query = keychainQuery(account: account)
        // Remove attributes not valid for update
        let updateAttributes: [String: Any] = [kSecValueData as String: data]

        if SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess {
            SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
        } else {
            query[kSecValueData as String] = data
            SecItemAdd(query as CFDictionary, nil)
        }
    }

    private func keychainWriteString(_ value: String, account: String) {
        guard let data = value.data(using: .utf8) else { return }
        keychainWriteData(data, account: account)
    }

    private func keychainDelete(account: String) {
        let query = keychainQuery(account: account)
        SecItemDelete(query as CFDictionary)
    }
}
