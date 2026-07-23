import Foundation

/// Single, shared directory for every vault file — inside the App Group container, so any
/// process that's a member of the App Group (main app, AutoFill extensions, Safari extension,
/// and eventually a thin Chrome-native-messaging host) can open a vault directly, with no
/// separate authoritative copy + mirrored snapshot to keep in sync.
///
/// Before 2026-07-23, each vault lived in the main app's private Application Support directory,
/// and only the currently-active one was mirrored into the App Group container as a read-only
/// snapshot for extensions (`DatabaseManager.copyVaultToAppGroup()`, now removed). That dual-file
/// model was the root cause of a whole class of staleness bugs (see project_security_bugs.md
/// §10/§12 in memory) and structurally couldn't support an extension ever writing to a vault.
/// Unifying on one location removes both problems at once.
enum VaultStorage {

    /// The directory every vault file (all vaults, not just the active one) lives in.
    static var directory: URL {
        let dir = appGroupVaultsDirectory ?? legacyDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        migrateLegacyFilesIfNeeded(into: dir)
        return dir
    }

    private static var appGroupVaultsDirectory: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: AppGroup.suiteName)?
            .appendingPathComponent("vaults", isDirectory: true)
    }

    /// Pre-2026-07-23 location. Kept only as a migration source and a fallback if the App Group
    /// container is ever unreachable (shouldn't happen given the entitlement is already required
    /// for AutoFill/Safari-extension support, but fail safe rather than crash).
    private static var legacyDirectory: URL {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("mypwdtool", isDirectory: true)
    }

    /// One-time best-effort copy (not move — never delete the user's existing files
    /// automatically) of any `.mpt` vault file from the old location that isn't already present
    /// at the new one. Runs at most once per process launch.
    private static var didMigrate = false
    private static func migrateLegacyFilesIfNeeded(into newDir: URL) {
        guard !didMigrate else { return }
        didMigrate = true
        guard newDir != legacyDirectory,
              let files = try? FileManager.default.contentsOfDirectory(
                at: legacyDirectory, includingPropertiesForKeys: nil)
        else { return }
        for file in files where file.pathExtension == "mpt" {
            let dest = newDir.appendingPathComponent(file.lastPathComponent)
            guard !FileManager.default.fileExists(atPath: dest.path) else { continue }
            try? FileManager.default.copyItem(at: file, to: dest)
        }
    }
}
