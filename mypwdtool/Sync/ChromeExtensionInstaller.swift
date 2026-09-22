import Foundation

#if os(macOS)
/// Registers `MyPwdToolChromeHost` as Chrome's native-messaging host for this app's Chrome
/// extension — the macOS analogue of the Windows client's `NativeHostInstaller.kt`. Previously
/// the only way to do this was `Chrome Extension/native-messaging-host/install.sh`, a Terminal
/// script needing a locally-built Xcode target and a DerivedData binary path — not something a
/// real App Store user could ever run. This replaces that with an in-app Settings action.
///
/// Requires two things neither of which this file alone provides:
/// 1. `com.apple.security.temporary-exception.files.home-relative-path.read-write` on
///    `mypwdtool.entitlements`, scoped to Chrome's `NativeMessagingHosts` folder — that folder's
///    location is dictated by Chrome, not something we can relocate into our own App Group
///    container the way `ChromeHostSocketListener.swift`'s Unix socket was. Apple's docs frame
///    temporary exceptions as something to justify in App Review, not a guaranteed pass. If this
///    is rejected, the fallback is a proper unsandboxed helper registered via `SMAppService`
///    (macOS 13+) — a real, sanctioned mechanism for exactly this class of problem, but
///    meaningfully more work (a LaunchAgent plist, a separate helper bundle location, its own
///    registration/approval UX) — not attempted here since the entitlement approach should be
///    tried against a real TestFlight/App Review submission first.
/// 2. `MyPwdToolChromeHost` actually being embedded inside the app bundle at
///    `Contents/MacOS/MyPwdToolChromeHost`, alongside the main executable — a Copy Files build
///    phase (destination "Executables") plus a target dependency on `MyPwdToolChromeHost`, added
///    to the main `mypwdtool` target. Deliberately not done via a raw `project.pbxproj` edit here
///    (that kind of build-graph surgery is exactly what was flagged as too risky to hand-edit
///    when this target was first created — see the roadmap's IPC design history) — add it via
///    Xcode's own UI: select the `mypwdtool` target → Build Phases → "+" → New Copy Files Phase
///    → Destination "Executables" → drag the `MyPwdToolChromeHost` product into it; then Build
///    Phases → Target Dependencies → add `MyPwdToolChromeHost`.
enum ChromeExtensionInstaller {
    private static let hostName = "fr.tducray.mypwdtool.chromehost"

    /// Chrome Web Store item ID — derived from the item's public key, fixed once the item is
    /// created regardless of draft/review/publish state, so it's safe to bake in directly instead
    /// of asking the user to paste it from chrome://extensions. A locally loaded unpacked build
    /// still gets a different, key-less ID — the Settings UI keeps an override field for that case.
    static let publishedExtensionID = "bjiohdihkilmeeonjmniaajdneimfoaj"

    /// Microsoft Edge Add-ons store item's CRX ID — the identifier Edge actually uses in the
    /// `chrome-extension://<id>/` origin (equivalent to Chrome's extension ID; the store's
    /// separate "Store ID" is a Microsoft catalog identifier, not this). Submitted for review
    /// 2026-09-03; the ID itself is fixed regardless of review outcome (matches Kotlin's
    /// `NativeHostInstaller.PUBLISHED_EDGE_EXTENSION_ID`).
    static let publishedEdgeExtensionID: String? = "cdnbdaglgchhepajhknfbbhlnglpfokk"

    /// Firefox's add-on ID, unlike Chrome/Edge's, isn't assigned by the store — it's chosen by
    /// the developer and baked directly into `Firefox Extension/manifest.json`'s
    /// `browser_specific_settings.gecko.id`, so this is fixed from day one, no "not yet
    /// published" fallback ever needed for Firefox the way Chrome/Edge's IDs are (matches
    /// Kotlin's `NativeHostInstaller.PUBLISHED_FIREFOX_EXTENSION_ID`).
    static let publishedFirefoxExtensionID: String? = "mypwdtool@mypwdtool.com"

    enum InstallError: LocalizedError {
        case missingBinary
        case encodingFailed
        case homeDirectoryUnresolvable
        case noPublishedExtensionID(Browser)

        var errorDescription: String? {
            switch self {
            case .missingBinary:
                return String(localized: "MyPwdToolChromeHost isn't bundled inside this app yet — see ChromeExtensionInstaller.swift.")
            case .encodingFailed:
                return String(localized: "Failed to build the native-messaging manifest.")
            case .homeDirectoryUnresolvable:
                return String(localized: "Couldn't resolve your real home directory.")
            case .noPublishedExtensionID(let browser):
                return String(localized: "\(browser.displayName)'s extension isn't published yet — enter its ID manually below.")
            }
        }
    }

    /// `Contents/MacOS/MyPwdToolChromeHost` next to the main executable — resolved via
    /// `Bundle.main` rather than hardcoded, so it's correct wherever the app is actually
    /// installed (unlike the dev-only DerivedData path `install.sh` needed).
    private static var bundledHostBinaryURL: URL? {
        Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("MyPwdToolChromeHost")
    }

    /// `FileManager.default.homeDirectoryForCurrentUser` is silently redirected by App Sandbox to
    /// this app's own container (`~/Library/Containers/fr.tducray.mypwdtool/Data`), not the real
    /// user home — confirmed live (2026-08-12): the manifest wrote successfully, but to
    /// `.../Containers/.../Data/Library/Application Support/Google/Chrome/...`, invisible to the
    /// real Chrome running outside the sandbox. That write never actually exercised the
    /// temporary-exception entitlement either, since anywhere inside the app's own container is
    /// always writable regardless of it. Reading the real home directory straight from the POSIX
    /// user database via `getpwuid` bypasses Foundation's sandbox-aware path virtualization —
    /// this is the standard, documented workaround for this exact pitfall.
    private static func realHomeDirectory() -> URL? {
        guard let pw = getpwuid(getuid()) else { return nil }
        let path = FileManager.default.string(withFileSystemRepresentation: pw.pointee.pw_dir, length: strlen(pw.pointee.pw_dir))
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Whether the bundled host binary is present — lets the Settings UI show a clear "not
    /// available in this build yet" state instead of a confusing failure only after the user
    /// pastes an ID and taps Register.
    static var isHostBinaryBundled: Bool {
        guard let url = bundledHostBinaryURL else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// Registered independently per browser (not one shared multi-origin manifest) — a user
    /// running only Chrome shouldn't need Edge's extension ID (or vice versa) just to register
    /// the one they actually use, and each browser's `allowed_origins` only ever needs to name
    /// its own extension's ID anyway. Found live 2026-09-04: the combined single-manifest
    /// approach also collapsed Chrome's and Edge's *custom/unpacked-dev* IDs into one shared
    /// text field, which is wrong — those two IDs are independently assigned per browser, not a
    /// single override that applies to both.
    enum Browser: String, CaseIterable {
        case chrome, edge, firefox

        var displayName: String {
            switch self {
            case .chrome:  return "Chrome"
            case .edge:    return "Edge"
            case .firefox: return "Firefox"
            }
        }

        var publishedExtensionID: String? {
            switch self {
            case .chrome:  return ChromeExtensionInstaller.publishedExtensionID
            case .edge:    return ChromeExtensionInstaller.publishedEdgeExtensionID
            case .firefox: return ChromeExtensionInstaller.publishedFirefoxExtensionID
            }
        }

        /// Relative-to-home folder this browser scans for native-messaging hosts.
        fileprivate var nativeMessagingHostFolder: String {
            switch self {
            case .chrome:  return "Library/Application Support/Google/Chrome/NativeMessagingHosts"
            case .edge:    return "Library/Application Support/Microsoft Edge/NativeMessagingHosts"
            case .firefox: return "Library/Application Support/Mozilla/NativeMessagingHosts"
            }
        }

        /// Firefox's native-messaging host manifest names the caller differently: an
        /// `allowed_extensions` array of gecko add-on IDs, instead of Chrome/Edge's
        /// `allowed_origins` array of `chrome-extension://<id>/` origin URLs. Same underlying
        /// idea (whitelist exactly one caller), different JSON key/value shape.
        fileprivate var usesGeckoAllowedExtensions: Bool { self == .firefox }
    }

    /// Registers `browser`'s native-messaging host with an `allowed_origins` of exactly
    /// `extensionID` — pass `nil` to fall back to that browser's [Browser.publishedExtensionID].
    static func install(_ browser: Browser, extensionID: String? = nil) -> Result<Void, Error> {
        let resolvedID = extensionID?.isEmpty == false ? extensionID! : browser.publishedExtensionID
        print("[ChromeExtensionInstaller] install(\(browser.displayName), extensionID: \(resolvedID ?? "nil")) called")
        guard let resolvedID else {
            print("[ChromeExtensionInstaller] no extension ID available for \(browser.displayName) (not yet published)")
            return .failure(InstallError.noPublishedExtensionID(browser))
        }
        guard let hostBinary = bundledHostBinaryURL, FileManager.default.fileExists(atPath: hostBinary.path) else {
            print("[ChromeExtensionInstaller] missing binary — bundledHostBinaryURL=\(String(describing: bundledHostBinaryURL))")
            return .failure(InstallError.missingBinary)
        }
        var manifest: [String: Any] = [
            "name": hostName,
            "description": "My Pwd Tool native messaging host",
            "path": hostBinary.path,
            "type": "stdio",
        ]
        if browser.usesGeckoAllowedExtensions {
            manifest["allowed_extensions"] = [resolvedID]
        } else {
            manifest["allowed_origins"] = ["chrome-extension://\(resolvedID)/"]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted]) else {
            print("[ChromeExtensionInstaller] JSON encoding failed")
            return .failure(InstallError.encodingFailed)
        }
        guard let home = realHomeDirectory() else {
            print("[ChromeExtensionInstaller] couldn't resolve real home directory via getpwuid")
            return .failure(InstallError.homeDirectoryUnresolvable)
        }
        let targetDir = home.appendingPathComponent(browser.nativeMessagingHostFolder)
        let targetFile = targetDir.appendingPathComponent("\(hostName).json")
        print("[ChromeExtensionInstaller] writing to \(targetFile.path)")
        do {
            try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
            try data.write(to: targetFile, options: .atomic)
            let wroteOk = FileManager.default.fileExists(atPath: targetFile.path)
            print("[ChromeExtensionInstaller] write succeeded, file exists after write: \(wroteOk)")
            return .success(())
        } catch {
            print("[ChromeExtensionInstaller] write to \(browser.displayName) threw: \(error)")
            return .failure(error)
        }
    }
}
#endif
