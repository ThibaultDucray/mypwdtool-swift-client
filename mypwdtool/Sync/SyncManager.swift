import Foundation
import CryptoKit
import Combine

// MARK: - SyncError

enum SyncError: LocalizedError {
    case invalidServerURL
    case invalidPairingCode

    var errorDescription: String? {
        switch self {
        case .invalidServerURL:   return "URL serveur invalide"
        case .invalidPairingCode: return "Code de couplage invalide"
        }
    }
}

// MARK: - SyncManager

@MainActor
final class SyncManager: ObservableObject {

    static let shared = SyncManager()

    @Published private(set) var isConfigured: Bool = false
    @Published private(set) var isBusy: Bool = false

    private var pollTask: Task<Void, Never>?
    private var drainTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    private init() {
        isConfigured = SyncStore.shared.isConfigured

        // Start/stop polling whenever the vault locks or unlocks
        MasterPasswordManager.shared.$isUnlocked
            .receive(on: RunLoop.main)
            .sink { [weak self] unlocked in
                if unlocked { self?.startEngine() } else { self?.stopEngine() }
            }
            .store(in: &cancellables)
    }

    // MARK: - Engine lifecycle

    func startEngine() {
        guard SyncStore.shared.isConfigured else { return }
        isConfigured = true
        stopEngine()
        pollTask  = Task { [weak self] in await self?.pollLoop() }
        drainTask = Task { [weak self] in await self?.drainOutbox() }
    }

    func stopEngine() {
        pollTask?.cancel();  pollTask = nil
        drainTask?.cancel(); drainTask = nil
    }

    // MARK: - Enqueue entry change and send immediately

    func enqueueUpsert(_ entry: Entry) {
        guard SyncStore.shared.isConfigured else { return }
        SyncOutbox.shared.enqueue(SyncOutbox.Item(op: .upsert, entryId: entry.id,
                                                   updatedAt: entry.updatedAt, entry: entry))
        kickDrain()
    }

    func enqueueDelete(entryId: UUID) {
        guard SyncStore.shared.isConfigured else { return }
        SyncOutbox.shared.enqueue(SyncOutbox.Item(op: .delete, entryId: entryId,
                                                   updatedAt: Date(), entry: nil))
        kickDrain()
    }

    // MARK: - Create group (initiator)

    func createGroup(serverURL: String, deviceName: String) async throws -> String {
        isBusy = true
        defer { isBusy = false }

        let trimmedURL = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard URL(string: trimmedURL) != nil else { throw SyncError.invalidServerURL }

        let client = makeClient(serverURL: trimmedURL)
        let registration = try await client.registerDevice(name: deviceName)

        let sgk      = SyncCrypto.generateSGK()
        let streamId = UUID().uuidString

        let store = SyncStore.shared
        store.serverURL  = trimmedURL
        store.deviceId   = registration.deviceId
        store.inboxId    = registration.inboxId
        store.deviceName = deviceName
        store.streamId   = streamId
        store.sendToken  = registration.sendToken
        store.recvToken  = registration.recvToken
        store.sgk        = sgk
        store.isEnabled  = true

        isConfigured = true
        startEngine()

        return try encodePairingCode(serverURL: trimmedURL, streamId: streamId,
                                      sgk: sgk, inboxId: registration.inboxId,
                                      deviceName: deviceName)
    }

    // MARK: - Current pairing code (invite another device)

    func currentPairingCode() throws -> String {
        let store = SyncStore.shared
        guard let sgk = store.sgk else { throw SyncError.invalidPairingCode }
        return try encodePairingCode(serverURL: store.serverURL, streamId: store.streamId,
                                      sgk: sgk, inboxId: store.inboxId,
                                      deviceName: store.deviceName)
    }

    // MARK: - Join group (joiner)

    func joinGroup(pairingCodeString: String, deviceName: String) async throws {
        isBusy = true
        defer { isBusy = false }

        let trimmed = pairingCodeString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pairingData = base64urlDecode(trimmed) else { throw SyncError.invalidPairingCode }
        let pairing = try JSONDecoder().decode(PairingCode.self, from: pairingData)

        guard URL(string: pairing.serverURL) != nil else { throw SyncError.invalidServerURL }
        guard let sgk = base64urlDecode(pairing.sgk), sgk.count == 32 else {
            throw SyncError.invalidPairingCode
        }

        let client = makeClient(serverURL: pairing.serverURL)
        let registration = try await client.registerDevice(name: deviceName)

        let store = SyncStore.shared
        store.serverURL  = pairing.serverURL
        store.deviceId   = registration.deviceId
        store.inboxId    = registration.inboxId
        store.deviceName = deviceName
        store.streamId   = pairing.streamId
        store.sendToken  = registration.sendToken
        store.recvToken  = registration.recvToken
        store.sgk        = sgk
        store.isEnabled  = true

        let initiator = SyncPeer(inboxId: pairing.inboxId,
                                 deviceName: pairing.deviceName, addedAt: Date())
        var peers = store.peers
        if !peers.contains(where: { $0.inboxId == pairing.inboxId }) { peers.append(initiator) }
        store.peers = peers

        isConfigured = true
        startEngine()

        try await sendHello(client: client, store: store)
    }

    // MARK: - Disable sync

    func disableSync() async throws {
        isBusy = true
        defer { isBusy = false }
        stopEngine()
        let store = SyncStore.shared
        if !store.serverURL.isEmpty, let token = store.sendToken {
            try? await makeClient(serverURL: store.serverURL).deregisterDevice(sendToken: token)
        }
        store.clearAll()
        isConfigured = false
    }

    // MARK: - Poll loop

    private func pollLoop() async {
        let store = SyncStore.shared
        guard let recvToken = store.recvToken, !store.inboxId.isEmpty else { return }
        let client = makeClient(serverURL: store.serverURL)
        #if os(iOS)
        print("Starting poll loop iOS")
        #else
        print("Starting poll loop MacOS")
        #endif
        
        while !Task.isCancelled {
            do {
                let cursor = store.cursor.isEmpty ? nil : store.cursor
                #if os(iOS)
                let waitMs = 20_000
                #else
                let waitMs = 25_000
                #endif
                let response = try await client.pollMessages(
                    recvToken: recvToken,
                    inboxId: store.inboxId,
                    after: cursor,
                    limit: 100,
                    waitMs: waitMs
                )

                if !response.messages.isEmpty {
                    await processMessages(response.messages, store: store, client: client)
                }
                if !response.nextCursor.isEmpty {
                    store.cursor = response.nextCursor
                }
                // No sleep: long-poll already blocked for waitMs; re-poll immediately
            } catch is CancellationError {
                break
            } catch RelayError.tokenExpired {
                print("[Sync] token expired — re-registration required")
                break
            } catch {
                print("[Sync] poll error: \(error) — retrying in 30s")
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    // MARK: - Outbox drain

    private func drainOutbox() async {
        // Initial drain on start, then wait for kicks
        await sendOutboxItems()
    }

    private func kickDrain() {
        drainTask?.cancel()
        drainTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            await self?.sendOutboxItems()
        }
    }

    private func sendOutboxItems() async {
        let store = SyncStore.shared
        guard let sendToken = store.sendToken,
              let sgk = store.sgk,
              !store.peers.isEmpty else { return }

        let items = SyncOutbox.shared.drain()
        guard !items.isEmpty else { return }

        let client    = makeClient(serverURL: store.serverURL)
        let recipients = store.peers.map { $0.inboxId }
        let iso        = ISO8601DateFormatter()

        for item in items {
            guard !Task.isCancelled else { break }
            do {
                var payload = SyncPayload(
                    eventId: UUID().uuidString,
                    senderDeviceId: store.deviceId,
                    senderCounter: store.nextCounter(),
                    op: item.op,
                    entryId: item.entryId.uuidString,
                    updatedAt: iso.string(from: item.updatedAt)
                )

                if let entry = item.entry, let key = MasterPasswordManager.shared.key,
                   let vaultID = DatabaseManager.shared.vaultID {
                    payload.name      = entry.name
                    payload.username  = entry.username
                    payload.website   = entry.website
                    payload.entryType = entry.entryType.rawValue
                    payload.createdAt = iso.string(from: entry.createdAt)

                    func dec(_ blob: String?, field: String) -> String? {
                        guard let b = blob else { return nil }
                        return try? CryptoManager.decrypt(
                            b, key: key,
                            aad: CryptoManager.aad(vaultID: vaultID, entryID: entry.id, fieldName: field))
                    }
                    payload.password   = dec(entry.encryptedPassword,  field: "password")
                    payload.note       = dec(entry.encryptedNote,       field: "note")
                    payload.cardNumber = dec(entry.encryptedCardNumber, field: "card_number")
                    payload.cardExpiry = dec(entry.encryptedCardExpiry, field: "card_expiry")
                    payload.cardCVV    = dec(entry.encryptedCardCVV,    field: "card_cvv")
                }

                let payloadData = try JSONEncoder().encode(payload)
                let messageId   = UUID().uuidString

                let ciphertext = try SyncCrypto.encrypt(
                    payload: payloadData,
                    sgk: sgk,
                    messageId: messageId,
                    streamId: store.streamId,
                    senderDeviceId: store.deviceId,
                    recipientInboxIds: recipients,
                    senderCounter: payload.senderCounter
                )

                let msg = OutboundRelayMessage(
                    messageId: messageId,
                    streamId: store.streamId,
                    senderDeviceId: store.deviceId,
                    recipientInboxIds: recipients,
                    ciphertext: ciphertext,
                    encryptedIdentifier: nil,
                    ttlSeconds: nil,
                    cipherVersion: 1
                )
                _ = try await client.sendMessage(msg, sendToken: sendToken)

            } catch {
                print("[Sync] send error for \(item.entryId): \(error)")
                // Re-enqueue on failure so it isn't lost
                SyncOutbox.shared.enqueue(item)
            }
        }
    }

    // MARK: - Message processing

    private func processMessages(_ messages: [InboundRelayMessage],
                                  store: SyncStore, client: RelayAPIClient) async {
        var toAck: [String] = []

        for msg in messages {
            // Relay-level dedup (message_id)
            if store.hasApplied(eventId: msg.messageId) {
                toAck.append(msg.messageId)
                continue
            }
            guard let sgk = store.sgk else { continue }

            do {
                let payloadData = try SyncCrypto.decrypt(
                    ciphertext: msg.ciphertext,
                    sgk: sgk,
                    messageId: msg.messageId,
                    streamId: msg.streamId,
                    senderDeviceId: msg.senderDeviceId,
                    recipientInboxIds: msg.recipientInboxIds,
                    senderCounter: 0
                )
                let payload = try JSONDecoder().decode(SyncPayload.self, from: payloadData)

                // Event-level dedup (event_id)
                if store.hasApplied(eventId: payload.eventId) {
                    toAck.append(msg.messageId)
                    continue
                }

                applyPayload(payload, store: store)
                store.markApplied(eventId: payload.eventId)
                store.markApplied(eventId: msg.messageId)
                toAck.append(msg.messageId)
            } catch {
                print("[Sync] decrypt/apply error: \(error)")
            }
        }

        if !toAck.isEmpty, let recvToken = store.recvToken {
            try? await client.ackMessages(recvToken: recvToken,
                                          inboxId: store.inboxId,
                                          messageIds: toAck)
        }
    }

    // MARK: - Apply payload to local DB

    private func applyPayload(_ payload: SyncPayload, store: SyncStore) {
        switch payload.op {

        case .deviceHello:
            guard let inboxId = payload.inboxId,
                  let deviceName = payload.deviceName else { return }
            var peers = store.peers
            guard !peers.contains(where: { $0.inboxId == inboxId }) else { return }
            peers.append(SyncPeer(inboxId: inboxId, deviceName: deviceName, addedAt: Date()))
            store.peers = peers

        case .upsert:
            guard let entryIdStr = payload.entryId,
                  let entryId    = UUID(uuidString: entryIdStr),
                  let key        = MasterPasswordManager.shared.key,
                  let vaultID    = DatabaseManager.shared.vaultID else { return }

            let iso = ISO8601DateFormatter()
            let updatedAt = payload.updatedAt.flatMap { iso.date(from: $0) } ?? Date()
            let createdAt = payload.createdAt.flatMap { iso.date(from: $0) } ?? Date()
            let entryType = payload.entryType.flatMap { EntryType(rawValue: $0) } ?? .login

            func enc(_ val: String?, field: String) -> String? {
                guard let v = val, !v.isEmpty else { return nil }
                return try? CryptoManager.encrypt(
                    v, key: key,
                    aad: CryptoManager.aad(vaultID: vaultID, entryID: entryId, fieldName: field))
            }

            let db = DatabaseManager.shared
            if let existing = try? db.fetchAllEntries().first(where: { $0.id == entryId }) {
                guard updatedAt > existing.updatedAt else { return }   // last-write wins
                var updated = existing
                updated.name                = payload.name ?? existing.name
                updated.username            = payload.username
                updated.website             = payload.website
                updated.encryptedPassword   = enc(payload.password,   field: "password")
                updated.encryptedNote       = enc(payload.note,        field: "note")
                updated.encryptedCardNumber = enc(payload.cardNumber,  field: "card_number")
                updated.encryptedCardExpiry = enc(payload.cardExpiry,  field: "card_expiry")
                updated.encryptedCardCVV    = enc(payload.cardCVV,     field: "card_cvv")
                updated.entryType           = entryType
                updated.updatedAt           = updatedAt
                try? db.updateEntry(updated)
            } else {
                let entry = Entry(
                    id: entryId,
                    name: payload.name ?? "(sans nom)",
                    username: payload.username,
                    website: payload.website,
                    encryptedPassword:   enc(payload.password,   field: "password"),
                    encryptedNote:       enc(payload.note,        field: "note"),
                    encryptedCardNumber: enc(payload.cardNumber,  field: "card_number"),
                    encryptedCardExpiry: enc(payload.cardExpiry,  field: "card_expiry"),
                    encryptedCardCVV:    enc(payload.cardCVV,     field: "card_cvv"),
                    entryType: entryType,
                    createdAt: createdAt,
                    updatedAt: updatedAt
                )
                try? db.insertEntry(entry)
            }
            NotificationCenter.default.post(name: .databaseDidOpen, object: nil)

        case .delete:
            guard let entryIdStr = payload.entryId,
                  let entryId    = UUID(uuidString: entryIdStr) else { return }
            try? DatabaseManager.shared.deleteEntry(id: entryId)
            NotificationCenter.default.post(name: .databaseDidOpen, object: nil)
        }
    }

    // MARK: - device_hello

    private func sendHello(client: RelayAPIClient, store: SyncStore) async throws {
        guard let sgk = store.sgk, let sendToken = store.sendToken,
              !store.peers.isEmpty else { return }

        let payload = SyncPayload(
            eventId: UUID().uuidString,
            senderDeviceId: store.deviceId,
            senderCounter: store.nextCounter(),
            op: .deviceHello,
            inboxId: store.inboxId,
            deviceName: store.deviceName
        )
        let payloadData = try JSONEncoder().encode(payload)
        let messageId   = UUID().uuidString
        let recipients  = store.peers.map { $0.inboxId }

        let ciphertext = try SyncCrypto.encrypt(
            payload: payloadData,
            sgk: sgk,
            messageId: messageId,
            streamId: store.streamId,
            senderDeviceId: store.deviceId,
            recipientInboxIds: recipients,
            senderCounter: payload.senderCounter
        )
        let msg = OutboundRelayMessage(
            messageId: messageId, streamId: store.streamId,
            senderDeviceId: store.deviceId, recipientInboxIds: recipients,
            ciphertext: ciphertext, encryptedIdentifier: nil,
            ttlSeconds: nil, cipherVersion: 1
        )
        _ = try await client.sendMessage(msg, sendToken: sendToken)
    }

    // MARK: - Helpers

    private func makeClient(serverURL: String) -> RelayAPIClient {
        RelayAPIClient(baseURL: URL(string: serverURL)!)
    }

    private func encodePairingCode(serverURL: String, streamId: String,
                                    sgk: Data, inboxId: String,
                                    deviceName: String) throws -> String {
        let code = PairingCode(serverURL: serverURL, streamId: streamId,
                               sgk: base64urlEncode(sgk), inboxId: inboxId,
                               deviceName: deviceName)
        return base64urlEncode(try JSONEncoder().encode(code))
    }
}
