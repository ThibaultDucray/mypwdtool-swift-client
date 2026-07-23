import Foundation

#if os(macOS)
import Darwin

/// Unix-domain-socket server for `MyPwdToolChromeHost`.
///
/// This replaces an earlier attempt built on `NSXPCListener(machServiceName:)`, which turned out
/// not to work for this specific process relationship and was confirmed live, not just
/// suspected: every connection attempt failed with "Couldn't communicate with a helper
/// application." Mach-service XPC is designed for embedded XPC Services (their own bundle,
/// registered and launched on demand by launchd) — a plain CLI executable Chrome launches
/// independently, with no launchd registration and no parent/child relationship to this app,
/// never gets a working bootstrap lookup. A Unix domain socket has no such registration
/// requirement: any process that knows the path and can open it can connect, which is exactly
/// what's needed here. This was the fallback the IPC security design note in project_roadmap.md
/// memory already anticipated.
///
/// Peer verification originally used `SecCodeCopyGuestWithAttributes`/`SecCodeCheckValidity` to
/// confirm the connecting process's code-signing Team ID — confirmed live that this doesn't work
/// either: `SecCodeCopyGuestWithAttributes` itself fails (status 100001) when called from this
/// sandboxed process. A sandboxed app apparently can't freely introspect arbitrary other
/// processes' code signatures, same underlying shape as the Mach-service and `/tmp`-write
/// failures before it. Fell back to what the roadmap's own IPC design note already listed as the
/// recommended extra layer regardless of platform-specific peer verification: the socket file's
/// own permissions (owner-only, `chmod 0600`, inside this app's private App Group container —
/// only processes running as this exact user can reach it at all) as the primary boundary, plus
/// a compile-time shared token (`sharedAuthToken` below) every request must include, so a
/// same-user process that merely knows the container path can't just start silently proxying
/// requests. This is explicitly NOT real code-identity verification — see the relay master key's
/// own "anti-abuse gating, not authentication" framing (AppSecrets/RelayMasterKey.swift) for the
/// same honest caveat applied here.
final class ChromeHostSocketListener {

    static let shared = ChromeHostSocketListener()

    /// Must match `MyPwdToolChromeHost/main.swift`'s own constants.
    private static let authTokenKey = "_authToken"
    private static let sharedAuthToken = "mypwdtool-chromehost-v1-8f2c91ad"

    /// Fixed, well-known path both sides agree on — `MyPwdToolChromeHost/main.swift` has the
    /// equivalent literal path (it can't use `containerURL(forSecurityApplicationGroupIdentifier:)`
    /// itself: that API resolves based on the *calling* process's own App Group entitlement, and
    /// the host has none).
    ///
    /// This turned out to matter more than expected: an earlier attempt used a literal `/tmp`
    /// path, on the theory that `NSTemporaryDirectory()` alone was the problem (it resolves to a
    /// container-private path for this app). That still silently failed — confirmed live via
    /// `codesign -d --entitlements -`, this app actually has `com.apple.security.app-sandbox =
    /// true` (contrary to what this project's own docs said earlier — something changed, likely
    /// around when App Group support was added), which blocks binding a Unix socket at an
    /// arbitrary path outside the container just as it blocked the earlier Mach-service XPC
    /// attempt (arbitrary Mach service registration is also sandbox-restricted) — both failed
    /// the same underlying way, silently, no thrown Swift error to catch. The App Group
    /// container is the one place this sandboxed process is actually entitled to create a socket
    /// file outside its own private container; `MyPwdToolChromeHost`, unsandboxed, can still
    /// reach it via plain POSIX permissions (it's just a directory on disk owned by the same
    /// user) even though it isn't itself an App Group member.
    private static var socketPath: String {
        let container = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: AppGroup.suiteName)
        return (container ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("chromehost.sock").path
    }

    private var isRunning = false

    private init() {}

    /// Call once, main app only. Safe to call even if `MyPwdToolChromeHost` never actually gets
    /// installed/used — it's just an idle listener until something connects. Runs its accept
    /// loop on a background queue; each connection's actual work still hops to the main actor
    /// (see `handleClient`), matching how `SafariWebExtensionHandler` handles the same
    /// not-otherwise-synchronized shared state (`DatabaseManager`'s raw SQLite handle,
    /// `MasterPasswordManager`'s cached key).
    func start() {
        guard !isRunning else { return }
        isRunning = true
        DispatchQueue.global(qos: .utility).async { [self] in
            runServer()
        }
    }

    private func runServer() {
        let path = Self.socketPath
        unlink(path) // clear a stale socket file left over from a previous run, if any

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            close(fd)
            return
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { ptr in
            ptr.copyBytes(from: pathBytes)
            ptr[pathBytes.count] = 0
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                bind(fd, sockaddrPtr, addrLen)
            }
        }
        guard bindResult == 0 else { close(fd); return }

        chmod(path, 0o600)
        guard listen(fd, 8) == 0 else { close(fd); return }

        while isRunning {
            let clientFD = accept(fd, nil, nil)
            guard clientFD >= 0 else { continue }
            DispatchQueue.global(qos: .utility).async {
                self.handleClient(clientFD)
            }
        }
    }

    private func handleClient(_ fd: Int32) {
        defer { close(fd) }

        guard let requestData = Self.readFramedMessage(fd: fd) else { return }
        var message = (try? JSONSerialization.jsonObject(with: requestData)) as? [String: Any] ?? [:]
        guard message[Self.authTokenKey] as? String == Self.sharedAuthToken else { return }
        message.removeValue(forKey: Self.authTokenKey)

        let semaphore = DispatchSemaphore(value: 0)
        var responseData = Data()
        Task { @MainActor in
            let response = NativeMessageRouter.handle(message)
            responseData = (try? JSONSerialization.data(withJSONObject: response)) ?? Data()
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 10)

        Self.writeFramedMessage(responseData, fd: fd)
    }

    // MARK: - Framing (same 4-byte little-endian length prefix as Chrome's native-messaging
    // protocol — the host just passes the bytes it read from Chrome straight through here
    // unmodified, and the response goes back the same way, so nothing needs re-encoding).

    private static func readFramedMessage(fd: Int32) -> Data? {
        guard let lengthData = readExact(fd: fd, count: 4) else { return nil }
        let length = lengthData.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        guard length > 0, length < 10 * 1024 * 1024 else { return nil }
        return readExact(fd: fd, count: Int(length))
    }

    private static func readExact(fd: Int32, count: Int) -> Data? {
        var data = Data(capacity: count)
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < count {
            let toRead = min(buffer.count, count - data.count)
            let n = buffer.withUnsafeMutableBytes { ptr in read(fd, ptr.baseAddress, toRead) }
            guard n > 0 else { return nil }
            data.append(contentsOf: buffer[0..<n])
        }
        return data
    }

    private static func writeFramedMessage(_ data: Data, fd: Int32) {
        var length = UInt32(data.count)
        let lengthData = withUnsafeBytes(of: &length) { Data($0) }
        _ = lengthData.withUnsafeBytes { write(fd, $0.baseAddress, 4) }
        _ = data.withUnsafeBytes { write(fd, $0.baseAddress, data.count) }
    }
}
#endif
