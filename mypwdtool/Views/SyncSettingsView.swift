import SwiftUI
import CoreImage.CIFilterBuiltins
import Combine
internal import Vision

// MARK: - Platform-specific modifier helpers

private extension View {
    @ViewBuilder func autocapitalizationNever() -> some View {
#if os(iOS)
        self.textInputAutocapitalization(.never)
#else
        self
#endif
    }
    @ViewBuilder func keyboardTypeURL() -> some View {
#if os(iOS)
        self.keyboardType(.URL)
#else
        self
#endif
    }
}

// MARK: - SyncSettingsView

struct SyncSettingsView: View {
    @StateObject private var manager = SyncManager.shared
    @StateObject private var store   = StoreManager.shared
    @Environment(\.dismiss) private var dismiss

    // A single item-driven sheet instead of 4 independent `Bool` flags. SwiftUI's sheet
    // presentation is a state machine tied to the view it's attached to — when the paywall's
    // "purchased" callback dismissed itself (`showPaywall = false`) and asked to present the
    // create-group sheet (`showCreate = true`) in the same tick, macOS in particular could
    // silently drop the second presentation because the first sheet's dismissal hadn't
    // actually finished yet (this is what caused "purchase completes, but nothing opens
    // next," reported 2026-07-18). One `.sheet(item:)` makes dismiss→present a single
    // coherent transition SwiftUI sequences correctly, instead of racing two independent
    // Bool-driven `.sheet(isPresented:)` modifiers on the same view.
    private enum ActiveSheet: Identifiable {
        case create, join, paywall, addDevice
        var id: Self { self }
    }
    @State private var activeSheet: ActiveSheet?
    @State private var showDisableConfirm = false
    @State private var peerToRevoke: SyncPeer? = nil
    @State private var showRevokeConfirm = false
    @State private var errorMessage: String?

    var body: some View {
        FieldForm {
            if manager.isConfigured {
                configuredSections
            } else {
                unconfiguredSection
            }
        }
        .navigationTitle("Sync")
#if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
#endif
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .create:
                SyncCreateGroupView()
            case .join:
                SyncJoinGroupView()
            case .paywall:
                // Deliberately does NOT auto-chain to the create-group sheet on purchase
                // (tried that — see git history — and it still silently failed on macOS).
                // The purchase sheet StoreKit presents here is a system-level NSRemoteView,
                // not a SwiftUI one; its own teardown is async and outside our control, so
                // immediately presenting another sheet on the same window races AppKit's own
                // sheet-dismissal, not just SwiftUI's — no amount of SwiftUI-side state
                // management can reliably win that race. Simplest robust fix: just close the
                // paywall on purchase and let the user tap "Create a sync group" again — the
                // button is already gated on `store.isSyncPurchased` and unlocks immediately.
                SyncPaywallView(onPurchased: {
                    activeSheet = nil
                })
            case .addDevice:
                SyncShowPairingCodeView()
            }
        }
        .confirmationDialog(
            "Disable sync?",
            isPresented: $showDisableConfirm,
            titleVisibility: .visible
        ) {
            Button("Disable", role: .destructive) { disableSync() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This device will be unregistered from the server. Local data will not be deleted.")
        }
        .confirmationDialog(
            "Revoke \(peerToRevoke?.deviceName ?? "device")?",
            isPresented: $showRevokeConfirm,
            titleVisibility: .visible
        ) {
            Button("Revoke", role: .destructive) {
                if let peer = peerToRevoke { revokeDevice(peer) }
            }
            Button("Cancel", role: .cancel) { peerToRevoke = nil }
        } message: {
            Text("A revocation message will be sent to all devices. If \(peerToRevoke?.deviceName ?? "") is online, it will delete its vault contents and leave the sync group. This cannot be undone.")
        }
        .alert("Error", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    // MARK: - Not configured

    private var unconfiguredSection: some View {
        FieldSection {
            Button {
                if store.isSyncPurchased {
                    activeSheet = .create
                } else {
                    activeSheet = .paywall
                }
            } label: {
                HStack {
                    Label("Create a sync group", systemImage: "plus.circle")
                    Spacer()
                    if !store.isSyncPurchased {
                        Image(systemName: "lock.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)

            Button {
                activeSheet = .join
            } label: {
                Label("Join an existing group", systemImage: "qrcode.viewfinder")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)
        } header: {
            Text("Device sync")
        } footer: {
            Text(store.isSyncPurchased
                 ? "Sync encrypts all data end-to-end. The server can never read your passwords."
                 : "Creating a group requires a sync subscription. Joining an existing group is free.")
        }
    }

    // MARK: - Configured

    private var configuredSections: some View {
        let store = SyncStore.shared
        return Group {
            FieldSection {
                fieldRow("Name") {
                    // Deliberately NOT a live-typing binding straight to `manager.renameDevice`:
                    // that called renameDevice() (which resets lastHeartbeatSentAt and restarts
                    // the sync engine) on every keystroke, so each new keystroke's engine restart
                    // cancelled the in-flight heartbeat send from the previous one — the rename
                    // never actually reached the relay. Committing once, on submit/blur, avoids
                    // that entirely.
                    DeviceNameField(store: store, manager: manager)
                }
                fieldRow("Server") {
                    // Smaller + secondary-colored, unlike the editable-looking fields above —
                    // this is read-only informational text, not something to tap/edit.
                    Text(store.serverURL)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let progress = manager.syncProgress {
                    HStack {
                        Label("Syncing \(progress.sent)/\(progress.total) entries…",
                              systemImage: "arrow.triangle.2.circlepath")
                        Spacer()
                        ProgressView(value: Double(progress.sent), total: Double(max(progress.total, 1)))
                            .frame(width: 80)
                    }
                    .foregroundColor(.secondary)
                } else {
                    Button {
                        manager.forceSyncNow()
                    } label: {
                        Label("Sync now", systemImage: "arrow.triangle.2.circlepath")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.bordered)
                    .disabled(manager.isBusy)
                }
            } header: {
                Text("This device")
            } footer: {
                Text("The relay server is [open source](https://github.com/ThibaultDucray/e2eerelay) — the code that routes your encrypted sync traffic can be independently reviewed.")
            }

            FieldSection("Paired devices") {
                if manager.peers.isEmpty {
                    Text("No paired devices")
                        .foregroundColor(.secondary)
                } else {
                    ForEach(manager.peers) { peer in
                        peerRow(peer)
                    }
                }
            } footer: {
                // Peer discovery relies on short-polling, not a push notification — a device
                // that just joined only becomes visible here once this device's own next poll
                // happens to pick up its announcement, up to a full poll interval away (60s on
                // macOS, 120s on iOS) worst case. Reported live (2026-07-31) as "didn't appear"
                // when checked before that window elapsed.
                Text("A newly added device can take up to a minute to appear here.")
            }

            FieldSection {
                Button {
                    activeSheet = .addDevice
                } label: {
                    HStack {
                        Label("Add a device…", systemImage: "qrcode")
                        Spacer()
                        addDeviceRemainingLabel
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.bordered)
            } footer: {
                Text("Shows the pairing code to scan on the new device.")
            }

            FieldSection {
                Button(role: .destructive) {
                    showDisableConfirm = true
                } label: {
                    Label("Disable sync", systemImage: "xmark.circle")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.bordered)
                .disabled(manager.isBusy)
            }
        }
    }

    // Surfaces SyncManager.canShowPairingCode's one-shot limit before the user taps through and
    // hits the error — a device without an active subscription only gets one invite per vault.
    // Reported live (2026-07-30): the limit existed but was invisible until it was already used
    // up. Nothing shown once subscribed, since the limit doesn't apply then.
    @ViewBuilder
    private var addDeviceRemainingLabel: some View {
        if !store.isSyncPurchased {
            Text(manager.canShowPairingCode ? "1 left" : "0 left")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    @ViewBuilder
    private func peerRow(_ peer: SyncPeer) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Label(peer.deviceName, systemImage: "laptopcomputer.and.iphone")
                    if peer.isSuspended {
                        Text("Suspended")
                            .font(.caption2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.15))
                            .foregroundStyle(.orange)
                            .clipShape(Capsule())
                    }
                }
                if let seen = peer.lastSeenAt {
                    Text("Last seen \(seen.formatted(.relative(presentation: .named)))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            // Suspend / Resume toggle
            Button {
                toggleSuspend(peer)
            } label: {
                Image(systemName: peer.isSuspended ? "play.circle" : "pause.circle")
                    .foregroundStyle(peer.isSuspended ? .green : .orange)
            }
            .buttonStyle(.plain)
            .help(peer.isSuspended ? "Resume \(peer.deviceName)" : "Suspend \(peer.deviceName)")
            // Revoke button
            Button(role: .destructive) {
                peerToRevoke = peer
                showRevokeConfirm = true
            } label: {
                Image(systemName: "xmark.shield")
                    .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
            .help("Revoke \(peer.deviceName)")
            .disabled(manager.isBusy)
        }
    }

    // MARK: - Actions

    private func disableSync() {
        Task {
            do {
                try await manager.disableSync()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func toggleSuspend(_ peer: SyncPeer) {
        let store = SyncStore.shared
        if let idx = store.peers.firstIndex(where: { $0.id == peer.id }) {
            store.peers[idx].isSuspended.toggle()
        }
    }

    private func revokeDevice(_ peer: SyncPeer) {
        Task {
            // Always succeeds locally now — the relay broadcast/key rotation are
            // best-effort inside revokeDevice and never block the local removal.
            await manager.revokeDevice(peer: peer)
            peerToRevoke = nil
        }
    }
}

// MARK: - DeviceNameField

/// Editable "This device" name field. Commits explicitly — via the "OK" button that appears
/// once `draft` differs from the saved name, or via Return — never implicitly on blur/dismiss:
/// clicking away with no explicit confirmation was found to silently discard the edit (no save,
/// no relay update), which is confusing. Committing only once, rather than on every keystroke,
/// also matters for correctness — `manager.renameDevice(to:)` restarts the sync engine to push
/// the new name out immediately, and doing that on every keystroke would cancel the previous
/// keystroke's in-flight heartbeat/relay-PATCH before it ever went out.
private struct DeviceNameField: View {
    let store: SyncStore
    let manager: SyncManager
    @State private var draft: String = ""

    private var isDirty: Bool {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed != store.deviceName
    }

    var body: some View {
        HStack {
            TextField("Device name", text: $draft)
                .multilineTextAlignment(.leading)
                .autocapitalizationNever()
                .onAppear { draft = store.deviceName }
                .onSubmit { commit() }
            if isDirty {
                Button("OK") { commit() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
    }

    private func commit() {
        guard isDirty else { return }
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        manager.renameDevice(to: trimmed)
        draft = trimmed
    }
}

// MARK: - SyncCreateGroupView

struct SyncCreateGroupView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var manager = SyncManager.shared

    #if DEVSERVER
    @State private var serverURL   = "http://localhost:8080/relay/v3"
    #else
    @State private var serverURL   = "https://relay.tducray.fr/relay/v3"
    #endif
    @State private var deviceName  = defaultDeviceName()
    @State private var pairingCode: String?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            if let code = pairingCode {
                pairingCodeDisplay(code: code)
            } else {
                setupForm
            }
        }
    }

    // MARK: Setup form

    private var setupForm: some View {
        FieldForm {
            FieldSection {
                fieldRow("Relay server URL") {
                    Text(serverURL)
                }
            }

            FieldSection {
                fieldRow("This device's name") {
                    TextField(deviceNamePlaceholder(), text: $deviceName)
                }
            }

            if let err = errorMessage {
                FieldSection {
                    Text(err).foregroundColor(.red).font(.caption)
                }
            }
        }
        .navigationTitle("Create group")
#if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
#endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                if manager.isBusy {
                    ProgressView()
                } else {
                    Button("Create") { createGroup() }
                        .disabled(serverURL.isEmpty || deviceName.isEmpty)
                }
            }
        }
    }

    // MARK: Pairing code display

    private func pairingCodeDisplay(code: String) -> some View {
        ScrollView {
            VStack(spacing: 24) {
                Text("Group created")
                    .font(.title2.bold())

                Text("On the other device, go to Settings › Sync › Join and scan this code or paste it.")
                    .font(.callout)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)

                QRCodeView(content: code)
                    .frame(width: 220, height: 220)

                Text(code)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)

                Button {
#if os(iOS)
                    UIPasteboard.general.string = code
#else
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
#endif
                } label: {
                    Label("Copy code", systemImage: "doc.on.doc")
                }
                .buttonStyle(.bordered)
            }
            .padding()
        }
        .navigationTitle("Pairing code")
#if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
#endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Close") { dismiss() }
            }
        }
    }

    // MARK: Action

    private func createGroup() {
        errorMessage = nil
        Task {
            do {
                let code = try await manager.createGroup(serverURL: serverURL, deviceName: deviceName)
                pairingCode = code
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - SyncJoinGroupView

struct SyncJoinGroupView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var manager = SyncManager.shared

    @State private var pairingCode  = ""
    @State private var deviceName   = defaultDeviceName()
    @State private var errorMessage: String?
    @State private var didJoin      = false
#if os(iOS)
    @State private var showScanner  = false
#endif

    var body: some View {
        NavigationStack {
            if didJoin {
                successView
            } else {
                joinForm
            }
        }
#if os(iOS)
        .sheet(isPresented: $showScanner) {
            QRScannerSheet { scanned in
                pairingCode = scanned
                showScanner = false
            }
        }
#endif
    }

    private var joinForm: some View {
        FieldForm {
            FieldSection {
                fieldRow("This device's name") {
                    TextField(deviceNamePlaceholder(), text: $deviceName)
                }
            }

#if os(iOS)
            FieldSection {
                Button {
                    showScanner = true
                } label: {
                    Label("Scan QR code", systemImage: "qrcode.viewfinder")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.bordered)
            } header: {
                Text("Pairing code")
            } footer: {
                Text("Scan the QR code shown on the other device, or paste the text code below.")
            }
#endif

#if os(iOS)
            FieldSection {
                fieldRow("Pairing code") {
                    TextField("Paste the code here…", text: $pairingCode, axis: .vertical)
                        .lineLimit(3...6)
                        .font(.system(.caption2, design: .monospaced))
                        .autocapitalizationNever()
                        .autocorrectionDisabled()
                }
            }
#else
            FieldSection {
                fieldRow("Pairing code") {
                    TextField("Paste the code here…", text: $pairingCode, axis: .vertical)
                        .lineLimit(3...6)
                        .font(.system(.caption2, design: .monospaced))
                        .autocorrectionDisabled()
                }
            } footer: {
                Text("Get this code from Settings › Sync › Add a device.")
            }
#endif

            if let err = errorMessage {
                FieldSection { Text(err).foregroundColor(.red).font(.caption) }
            }
        }
        .navigationTitle("Join group")
#if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
#endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                if manager.isBusy {
                    ProgressView()
                } else {
                    Button("Join") { joinGroup() }
                        .disabled(pairingCode.isEmpty || deviceName.isEmpty)
                }
            }
        }
    }

    private var successView: some View {
        VStack(spacing: 20) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 64))
                .foregroundColor(.green)
            Text("Pairing successful")
                .font(.title2.bold())
            Text("This device will automatically sync your encrypted data.")
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)

            if let progress = manager.syncProgress {
                VStack(spacing: 8) {
                    ProgressView(value: Double(progress.sent), total: Double(max(progress.total, 1)))
                        .frame(maxWidth: 240)
                    Text("Syncing \(progress.sent)/\(progress.total) entries…")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.top, 4)
            }
        }
        .padding()
        .navigationTitle("Pairing successful")
#if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
#endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Close") { dismiss() }
            }
        }
    }

    private func joinGroup() {
        errorMessage = nil
        Task {
            do {
                try await manager.joinGroup(pairingCodeString: pairingCode, deviceName: deviceName)
                didJoin = true
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - SyncShowPairingCodeView

/// Shows the pairing code for an already-registered device so it can invite
/// additional devices to the sync group.
struct SyncShowPairingCodeView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var pairingCode: String?
    @State private var errorMessage: String?
    // Only set when the failure was specifically the one-shot invite limit (as opposed to e.g.
    // a missing SGK) — that's the one case where showing a way to purchase/restore makes sense.
    @State private var isOneShotError = false
    @State private var showPaywall = false

    var body: some View {
        // Deliberately a top-level swap, not a nested `.sheet` and not nested inside this view's
        // own NavigationStack below (SyncPaywallView has its own) — presenting SyncPaywallView
        // (and therefore StoreKit's own native purchase-confirmation UI) from a sheet already
        // stacked on top of this one produced, on macOS only, the console warning "'RemoteView' as
        // a subview of NSHostingView is not supported and will result in a broken view
        // hierarchy": the purchase itself completed at the StoreKit level (Transaction.updates
        // fired with a valid, unrevoked transaction) but Transaction.currentEntitlements came back
        // empty right after, so the app never observed its own successful purchase. Reproduced
        // live (2026-07-30); a fresh iOS Simulator run was unaffected, consistent with this being
        // an AppKit-hosting-specific bug, not an app logic bug. Swapping the whole view keeps
        // everything on the one sheet StoreKit's UI is already anchored to, instead of stacking a
        // second one (or nesting a second NavigationStack) on top of it.
        if showPaywall {
            SyncPaywallView(onPurchased: {
                showPaywall = false
                // A purchase/restore just unlocked unlimited invites — pick straight back up
                // rather than leaving the user staring at the same error they just resolved.
                errorMessage = nil
                isOneShotError = false
                pairingCode = nil
                Task {
                    do {
                        pairingCode = try SyncManager.shared.currentPairingCode()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            })
        } else {
            pairingCodeBody
        }
    }

    private var pairingCodeBody: some View {
        NavigationStack {
            Group {
                if let code = pairingCode {
                    ScrollView {
                        VStack(spacing: 24) {
                            Text("On the new device, go to Settings › Sync › Join and scan this code or paste it.")
                                .font(.callout)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)

                            QRCodeView(content: code)
                                .frame(width: 220, height: 220)

                            Text(code)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal)

                            Button {
#if os(iOS)
                                UIPasteboard.general.string = code
#else
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(code, forType: .string)
#endif
                            } label: {
                                Label("Copy code", systemImage: "doc.on.doc")
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding()
                    }
                } else if let err = errorMessage {
                    // ContentUnavailableView's default title is large/bold — reads as an alarming
                    // system-level error for what's actually just "you've used your free invite,"
                    // an expected/routine state, not a failure. Reported live (2026-07-30) as
                    // "too bold too big." A plain callout-sized message matches the tone of every
                    // other error/status text in this screen (e.g. the "paired devices" footer).
                    VStack(spacing: 16) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.title)
                            .foregroundColor(.secondary)
                        Text(err)
                            .font(.callout)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                        if isOneShotError {
                            Button {
                                showPaywall = true
                            } label: {
                                Label("View subscription options", systemImage: "star.circle")
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding()
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("Add a device")
#if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
#endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .task {
                do {
                    pairingCode = try SyncManager.shared.currentPairingCode()
                } catch SyncError.oneShotInviteAlreadyUsed {
                    errorMessage = SyncError.oneShotInviteAlreadyUsed.localizedDescription
                    isOneShotError = true
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}

// MARK: - QRCodeView

struct QRCodeView: View {
    let content: String

    var body: some View {
        if let image = generateQRCode(from: content) {
            image
                .interpolation(.none)
                .resizable()
                .scaledToFit()
        } else {
            Image(systemName: "qrcode")
                .resizable()
                .scaledToFit()
                .foregroundColor(.secondary)
        }
    }

    private func generateQRCode(from string: String) -> Image? {
        let context = CIContext()
        let filter  = CIFilter.qrCodeGenerator()
        filter.message          = Data(string.utf8)
        filter.correctionLevel  = "M"

        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }

#if os(iOS)
        return Image(uiImage: UIImage(cgImage: cgImage))
#else
        return Image(nsImage: NSImage(cgImage: cgImage, size: scaled.extent.size))
#endif
    }
}

// MARK: - Default device name

private func defaultDeviceName() -> String {
#if os(iOS)
    return UIDevice.current.name
#else
    return Host.current().localizedName ?? "Mac"
#endif
}

/// Placeholder text shown only if the user clears the pre-filled `defaultDeviceName()` —
/// adapted per device type/platform instead of a hardcoded "My iPhone" that showed even
/// on iPad and Mac (used identically by both the create-group and join-group forms).
private func deviceNamePlaceholder() -> String {
#if os(iOS)
    return UIDevice.current.userInterfaceIdiom == .pad
        ? String(localized: "My iPad")
        : String(localized: "My iPhone")
#else
    return String(localized: "My Mac")
#endif
}

// MARK: - QR scanner (iOS only)

#if os(iOS)
import VisionKit

/// Full-screen sheet that activates the camera and resolves on the first QR code found.
struct QRScannerSheet: View {
    let onScan: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if DataScannerViewController.isSupported {
                    DataScannerRepresentable {
                        onScan($0)
                        dismiss()
                    }
                    .ignoresSafeArea()
                } else {
                    ContentUnavailableView(
                        "Scanner unavailable",
                        systemImage: "qrcode.viewfinder",
                        description: Text("This model does not support QR code scanning.")
                    )
                }
            }
            .navigationTitle("Scan QR code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

private struct DataScannerRepresentable: UIViewControllerRepresentable {
    let onScan: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onScan: onScan) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let vc = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isPinchToZoomEnabled: true,
            isGuidanceEnabled: true,
            isHighlightingEnabled: true
        )
        vc.delegate = context.coordinator
        return vc
    }

    func updateUIViewController(_ vc: DataScannerViewController, context: Context) {
        try? vc.startScanning()
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let onScan: (String) -> Void
        private var fired = false

        init(onScan: @escaping (String) -> Void) { self.onScan = onScan }

        func dataScanner(_ dataScanner: DataScannerViewController,
                         didAdd addedItems: [RecognizedItem],
                         allItems: [RecognizedItem]) {
            guard !fired else { return }
            for item in addedItems {
                if case .barcode(let code) = item, let value = code.payloadStringValue {
                    fired = true
                    dataScanner.stopScanning()
                    onScan(value)
                    return
                }
            }
        }
    }
}
#endif
