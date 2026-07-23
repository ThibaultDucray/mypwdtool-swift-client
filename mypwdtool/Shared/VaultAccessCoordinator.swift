import Foundation

/// Coordinates exclusive write access to the shared vault file (see `VaultStorage.swift`)
/// across processes — the main app today, and eventually the Safari extension / a future Chrome
/// native-messaging host, once either can write a newly-captured or changed password. Two
/// processes must never hold the vault open for write at the same time.
///
/// Built on Darwin notifications (`CFNotificationCenterGetDarwinNotifyCenter`) — a system-wide,
/// entitlement-free pub/sub that works between sandboxed and unsandboxed processes alike (unlike
/// the App Group container, which only gives file access, or XPC, which needs an explicit
/// service). Notifications carry no payload, so this is a name-only release/ack/reclaim
/// handshake, not a general message bus — actual request/response payloads travel over native
/// messaging (Safari/Chrome) or XPC (the future Chrome host), this only answers "who's allowed
/// to hold the file open for write right now."
///
/// `@MainActor`-isolated throughout, matching the constraint `requestExclusiveAccess` already
/// documented (Darwin notification delivery depends on this process's run loop still pumping,
/// which every real caller here already guarantees by being on the main actor) — made explicit
/// rather than implicit after Swift's concurrency checker caught a real gap on iOS (stricter
/// than macOS's build settings for this target): a nested function inside a
/// `withCheckedContinuation` closure doesn't automatically inherit the enclosing actor context.
@MainActor
enum VaultAccessCoordinator {

    private enum Signal: String {
        /// Posted by a process that wants to write: "if you're holding the vault open, close it."
        case releaseRequest = "fr.tducray.mypwdtool.vault.releaseRequest"
        /// Posted by whoever was holding it, once it has actually closed its connection.
        case released = "fr.tducray.mypwdtool.vault.released"
        /// Posted by the writer once it's done, so the previous holder knows it can reopen.
        case reclaim = "fr.tducray.mypwdtool.vault.reclaim"
    }

    private static let center = CFNotificationCenterGetDarwinNotifyCenter()

    // MARK: - Requesting write access (called by whoever wants to write)

    /// Asks any current holder to release the vault, waits briefly for its ack, then returns
    /// regardless of whether one arrived. Deliberately **not** thread-blocking (no
    /// `DispatchSemaphore.wait`) — Darwin notification delivery depends on this process's run
    /// loop still pumping, so a synchronous block here would starve the very callback it's
    /// waiting on. Must be called from a context whose run loop keeps running while suspended
    /// (true for `@MainActor` code, which is how every current caller in this codebase works).
    ///
    /// Returns `true` if a holder acked, `false` if the timeout elapsed first — which isn't
    /// necessarily an error: it also just means no other process currently has the vault open,
    /// so there's nothing to wait for and the caller can go ahead and open it itself.
    @discardableResult
    static func requestExclusiveAccess(timeout: TimeInterval = 1.0) async -> Bool {
        await withCheckedContinuation { continuation in
            var didResume = false
            @MainActor func resumeOnce(_ result: Bool) {
                guard !didResume else { return }
                didResume = true
                removeObserver(for: .released)
                continuation.resume(returning: result)
            }
            setHandler(for: .released) { resumeOnce(true) }
            addObserver(for: .released)
            post(.releaseRequest)
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                resumeOnce(false)
            }
        }
    }

    /// Tells any process waiting in `observeAsHolder`'s reclaim handler that it can reopen now.
    /// Call once the write is durably committed and the vault has been closed on this side.
    static func notifyWriteComplete() {
        post(.reclaim)
    }

    // MARK: - Holding the vault open (called by whichever process keeps a long-lived connection)

    /// Bumped on every actual reclaim (explicit `.reclaim` message or the timeout below) so a
    /// stale timer from an earlier release cycle can tell it's stale and no-op instead of
    /// double-firing `onReclaim`.
    private static var releaseGeneration = 0

    /// Registers this process as a long-lived holder. `onReleaseRequested` must close the vault
    /// connection before returning — `.released` is posted immediately after it returns, so
    /// keep it fast and synchronous. `onReclaim` should reopen the vault. Call once, typically
    /// at app launch; overwrites any previously-registered holder handlers in this process.
    ///
    /// `staleReleaseTimeout`: if the requester never posts `.reclaim` (crashed, or its host
    /// process — e.g. Safari — quit mid-write), `onReclaim` still fires on its own after this
    /// long. That's safe, not just convenient: SQLite's own file locking is the actual guarantee
    /// against concurrent writes (a writer holds a real lock during its transaction; the loser
    /// gets `SQLITE_BUSY`, not corruption), so this handshake only exists to avoid that error in
    /// the common case — reopening optimistically after a timeout can't cause data loss, at
    /// worst it's a rare, self-recovering busy error if it races the tail of a real write.
    static func observeAsHolder(
        staleReleaseTimeout: TimeInterval = 5.0,
        onReleaseRequested: @escaping () -> Void,
        onReclaim: @escaping () -> Void
    ) {
        setHandler(for: .releaseRequest) {
            onReleaseRequested()
            post(.released)
            releaseGeneration += 1
            let myGeneration = releaseGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + staleReleaseTimeout) {
                guard releaseGeneration == myGeneration else { return }
                releaseGeneration += 1
                onReclaim()
            }
        }
        setHandler(for: .reclaim) {
            releaseGeneration += 1
            onReclaim()
        }
        addObserver(for: .releaseRequest)
        addObserver(for: .reclaim)
    }

    /// Undoes `observeAsHolder`. Not currently called anywhere — included for completeness/tests.
    static func stopObservingAsHolder() {
        removeObserver(for: .releaseRequest)
        removeObserver(for: .reclaim)
    }

    // MARK: - Darwin notification plumbing

    /// `CFNotificationCenterAddObserver`'s callback is a C function pointer and can't capture
    /// context, so handlers are dispatched through this single shared box instead, keyed by
    /// signal. Distinct requester-role (`.released`) and holder-role (`.releaseRequest`/
    /// `.reclaim`) signals mean a process acting as both (never happens today, but not
    /// structurally prevented) wouldn't collide.
    private final class HandlerBox {
        static let shared = HandlerBox()
        var handlers: [Signal: @MainActor () -> Void] = [:]
    }

    private static func setHandler(for signal: Signal, handler: @escaping @MainActor () -> Void) {
        HandlerBox.shared.handlers[signal] = handler
    }

    /// The C callback itself can't be actor-isolated (function pointers can't capture context),
    /// but delivery is always observed to land on the main thread in practice — verified against
    /// two real separate processes, not just assumed (see the file-level doc comment) — so
    /// `assumeIsolated` here is asserting something already true at runtime, not hoping it is.
    private static func addObserver(for signal: Signal) {
        let observer = Unmanaged.passUnretained(HandlerBox.shared).toOpaque()
        CFNotificationCenterAddObserver(center, observer, { _, _, name, _, _ in
            guard let name = name, let signal = Signal(rawValue: name.rawValue as String) else { return }
            MainActor.assumeIsolated {
                HandlerBox.shared.handlers[signal]?()
            }
        }, signal.rawValue as CFString, nil, .deliverImmediately)
    }

    private static func removeObserver(for signal: Signal) {
        let observer = Unmanaged.passUnretained(HandlerBox.shared).toOpaque()
        CFNotificationCenterRemoveObserver(center, observer, CFNotificationName(signal.rawValue as CFString), nil)
        HandlerBox.shared.handlers[signal] = nil
    }

    private static func post(_ signal: Signal) {
        CFNotificationCenterPostNotification(
            center, CFNotificationName(signal.rawValue as CFString), nil, nil, true)
    }
}
