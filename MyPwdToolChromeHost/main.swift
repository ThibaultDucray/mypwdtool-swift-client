//
//  main.swift
//  MyPwdToolChromeHost
//  (touched 2026-09-16 to force a real relink while diagnosing a stale-binary build issue)
//
//  A thin, unsandboxed proxy Chrome launches directly as a native-messaging host (see
//  Chrome Extension/native-messaging-host/ for the install step referenced from
//  MyPwdTool-doc.md §6.4). Holds no key material and never touches the vault itself — every
//  request is just forwarded over a Unix domain socket to the already-running, already-unlocked
//  main app (Sync/ChromeHostSocketListener.swift), which does the actual work via
//  NativeMessageRouter (same JSON action vocabulary the Chrome extension's JS talks to
//  conceptually, and that SafariWebExtensionHandler.swift implements for Safari).
//
//  Originally built on XPC (NSXPCConnection(machServiceName:)) — confirmed live not to work for
//  this process relationship (the main app is sandboxed, and arbitrary Mach-service registration
//  is sandbox-restricted; there was also no launchd registration or parent/child relationship
//  between the two processes, which would have been a problem on its own). A plain `/tmp` Unix
//  socket was tried next and *also* failed the same way, silently — same root cause: the
//  sandboxed main app can't bind a socket at an arbitrary path outside its container either.
//  The App Group container is the one place it's actually entitled to do that.
//
//  If the main app isn't running (or the socket connection otherwise fails), every request just
//  gets an {"error": "app_not_running"}-style response — this deliberately does not try to
//  launch the app itself.
//

import Foundation
import Darwin

/// Must match `ChromeHostSocketListener`'s `socketPath` in the main app target.
///
/// This process IS entitled for `group.fr.tducray.mypwdtool` (see
/// MyPwdToolChromeHost.entitlements), so `containerURL(forSecurityApplicationGroupIdentifier:)`
/// resolves correctly — confirmed live 2026-09-16, once the separate App Sandbox init crash
/// (missing embedded CFBundleIdentifier, see build settings' `OTHER_LDFLAGS` comment) was fixed
/// and this code path actually ran for the first time. The previous assumption that this API
/// "would just return nil" was never actually verified, since the process always crashed at
/// sandbox init before reaching this line at all.
///
/// The prior fallback — `NSHomeDirectory() + "/Library/Group Containers/..."` — is wrong under
/// real sandboxing: `NSHomeDirectory()` returns this process's own *container* home
/// (`~/Library/Containers/fr.tducray.mypwdtool.ChromeHost/Data`), not the plain user home, so
/// the resulting path overflowed `sockaddr_un`'s 104-byte `sun_path` and every connection failed
/// with `socket_path_too_long` — also only ever exposed once sandbox init stopped crashing first.
/// `getpwuid`'s `pw_dir` gives the real, non-container-relative home as a last-resort fallback,
/// short-circuiting sandbox redirection entirely (POSIX API, not Foundation's sandboxed one).
private let socketPath: String = {
    if let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.fr.tducray.mypwdtool") {
        return containerURL.appendingPathComponent("chromehost.sock").path
    }
    let realHome = String(cString: getpwuid(getuid())?.pointee.pw_dir ?? strdup("/tmp"))
    return realHome + "/Library/Group Containers/group.fr.tducray.mypwdtool/chromehost.sock"
}()

/// Must match `ChromeHostSocketListener`'s own constants. See that file's doc comment for why
/// this exists (proper code-signing peer verification turned out to be sandbox-blocked too) and
/// its explicit "not real authentication" caveat — this is a compile-time shared token, not a
/// cryptographic identity check.
private let authTokenKey = "_authToken"
private let sharedAuthToken = "mypwdtool-chromehost-v1-8f2c91ad"

private func errorResponse(_ message: String) -> Data {
    (try? JSONSerialization.data(withJSONObject: ["error": message])) ?? Data()
}

// MARK: - Socket client

/// Synchronous — opens a fresh connection per request. Chrome's native-messaging protocol is
/// itself a blocking request/response loop over stdin/stdout, so there's nothing to gain from
/// persisting a connection across messages here, and a fresh connect/close per request avoids
/// having to handle the main app restarting mid-session.
private func sendOverSocket(_ jsonData: Data, timeout: TimeInterval = 5) -> Data {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return errorResponse("app_not_running") }
    defer { close(fd) }

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(socketPath.utf8)
    guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
        return errorResponse("socket_path_too_long")
    }
    withUnsafeMutableBytes(of: &addr.sun_path) { ptr in
        ptr.copyBytes(from: pathBytes)
        ptr[pathBytes.count] = 0
    }

    let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
    let connectResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
            connect(fd, sockaddrPtr, addrLen)
        }
    }
    guard connectResult == 0 else { return errorResponse("app_not_running") }

    var length = UInt32(jsonData.count)
    let lengthData = withUnsafeBytes(of: &length) { Data($0) }
    _ = lengthData.withUnsafeBytes { write(fd, $0.baseAddress, 4) }
    _ = jsonData.withUnsafeBytes { write(fd, $0.baseAddress, jsonData.count) }

    guard let responseLengthData = readExactFromSocket(fd: fd, count: 4) else {
        return errorResponse("no_response")
    }
    let responseLength = responseLengthData.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
    guard responseLength > 0, responseLength < 10 * 1024 * 1024 else {
        return errorResponse("bad_response")
    }
    return readExactFromSocket(fd: fd, count: Int(responseLength)) ?? errorResponse("no_response")
}

private func readExactFromSocket(fd: Int32, count: Int) -> Data? {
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

// MARK: - Chrome native-messaging framing
// https://developer.chrome.com/docs/extensions/develop/concepts/native-messaging
// A 4-byte little-endian message length, followed by that many bytes of UTF-8 JSON. Same framing
// on the way out.

private let stdin = FileHandle.standardInput
private let stdout = FileHandle.standardOutput

/// `FileHandle.read(upToCount:)` can return fewer bytes than requested on a pipe without that
/// meaning EOF, so this loops until it has exactly `count` bytes or genuinely hits EOF.
private func readExact(_ count: Int) -> Data? {
    var data = Data()
    while data.count < count {
        guard let chunk = try? stdin.read(upToCount: count - data.count), !chunk.isEmpty else {
            return nil
        }
        data.append(chunk)
    }
    return data
}

private func readMessage() -> Data? {
    guard let lengthData = readExact(4) else { return nil }
    let length = lengthData.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
    guard length > 0, length < 10 * 1024 * 1024 else { return nil } // sanity bound
    return readExact(Int(length))
}

private func writeMessage(_ data: Data) {
    var length = UInt32(data.count)
    let lengthData = withUnsafeBytes(of: &length) { Data($0) }
    stdout.write(lengthData)
    stdout.write(data)
}

// MARK: - Main loop

while let message = readMessage() {
    var payload = (try? JSONSerialization.jsonObject(with: message)) as? [String: Any] ?? [:]
    payload[authTokenKey] = sharedAuthToken
    let authedMessage = (try? JSONSerialization.data(withJSONObject: payload)) ?? message
    let response = sendOverSocket(authedMessage)
    writeMessage(response)
}
