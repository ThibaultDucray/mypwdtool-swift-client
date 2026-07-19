import Foundation
import Combine

// MARK: - VaultRecord

struct VaultRecord: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var filename: String   // e.g. "vault.mpt", "work.mpt" — relative to app support dir
    var createdAt: Date
    /// Last time this vault was made the active vault (set in `activateVault`/`createVault`/
    /// `migrateDefaultVaultIfNeeded`). Optional for backward compat with registries saved
    /// before this field existed — Codable synthesis decodes a missing key as nil. Used to
    /// detect vaults that have sync configured but have gone unattended for a while, since
    /// sync only runs for the currently-active vault (see Sync/VaultSyncAttention.swift).
    var lastActiveAt: Date?

    /// Absolute URL inside the app's Application Support/mypwdtool/ directory.
    var url: URL {
        VaultRegistry.vaultsDirectory.appendingPathComponent(filename)
    }

    /// True if this is the original default vault (backward-compat file name).
    var isDefault: Bool { filename == "vault.mpt" }
}

// MARK: - VaultRegistry

/// Manages the list of vault files and tracks which one is currently active.
/// Persisted in UserDefaults; vault files live in Application Support/mypwdtool/.
final class VaultRegistry: ObservableObject {

    static let shared = VaultRegistry()

    @Published private(set) var vaults: [VaultRecord] = []
    @Published private(set) var activeVaultID: UUID?

    private let defaults = UserDefaults.standard
    private enum Keys {
        static let vaults        = "vault_registry_vaults"
        static let activeVaultID = "vault_registry_active_id"
    }

    // MARK: - Vaults directory

    static var vaultsDirectory: URL {
        let dir = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("mypwdtool", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Init

    private init() {
        load()
    }

    // MARK: - Public API

    var activeVault: VaultRecord? {
        guard let id = activeVaultID else { return vaults.first }
        return vaults.first { $0.id == id }
    }

    /// Called once on first launch to register the existing default vault.mpt as "Personal".
    func migrateDefaultVaultIfNeeded() {
        guard vaults.isEmpty else { return }
        let defaultRecord = VaultRecord(
            id: UUID(),
            name: String(localized: "Personal"),
            filename: "vault.mpt",
            createdAt: Date(),
            lastActiveAt: Date()
        )
        vaults = [defaultRecord]
        activeVaultID = defaultRecord.id
        save()
    }

    /// Creates a new vault file, registers it, and sets it as active.
    @discardableResult
    func createVault(name: String) -> VaultRecord {
        let filename = sanitizedFilename(for: name)
        let record = VaultRecord(id: UUID(), name: name, filename: filename, createdAt: Date(), lastActiveAt: Date())
        vaults.append(record)
        save()
        return record
    }

    func renameVault(_ vault: VaultRecord, to newName: String) {
        guard let idx = vaults.firstIndex(where: { $0.id == vault.id }) else { return }
        vaults[idx].name = newName
        save()
    }

    /// Switches the active vault. Caller is responsible for locking + closing the current DB
    /// and opening/unlocking the new one.
    func activateVault(_ vault: VaultRecord) {
        activeVaultID = vault.id
        if let idx = vaults.firstIndex(where: { $0.id == vault.id }) {
            vaults[idx].lastActiveAt = Date()
        }
        save()
    }

    /// Deletes a vault file and removes its registry entry.
    /// The default vault cannot be deleted if it is the only vault.
    /// Callers should deregister that vault's sync device (SyncManager.deregisterSyncDevice)
    /// before calling this — not done here, since this file is also compiled into the
    /// AutoFill/Safari-extension targets, which don't link Sync/SyncManager.swift.
    func deleteVault(_ vault: VaultRecord) throws {
        guard vaults.count > 1 else {
            throw VaultRegistryError.cannotDeleteLastVault
        }
        // If deleting the active vault, switch to the first remaining one
        if activeVaultID == vault.id {
            let remaining = vaults.filter { $0.id != vault.id }
            activeVaultID = remaining.first?.id
        }
        vaults.removeAll { $0.id == vault.id }
        save()
        // Delete the file
        let fm = FileManager.default
        if fm.fileExists(atPath: vault.url.path) {
            try fm.removeItem(at: vault.url)
        }
    }

    // MARK: - Persistence

    private func load() {
        if let data = defaults.data(forKey: Keys.vaults),
           let records = try? JSONDecoder().decode([VaultRecord].self, from: data) {
            vaults = records
        }
        if let idStr = defaults.string(forKey: Keys.activeVaultID),
           let id = UUID(uuidString: idStr) {
            activeVaultID = id
        } else {
            activeVaultID = vaults.first?.id
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(vaults) {
            defaults.set(data, forKey: Keys.vaults)
        }
        if let id = activeVaultID {
            defaults.set(id.uuidString, forKey: Keys.activeVaultID)
        }
    }

    // MARK: - Helpers

    private func sanitizedFilename(for name: String) -> String {
        let base = name
            .lowercased()
            .components(separatedBy: .alphanumerics.inverted)
            .joined(separator: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        let safe = base.isEmpty ? "vault" : base
        // Ensure uniqueness
        var candidate = "\(safe).mpt"
        var suffix = 2
        let existing = Set(vaults.map { $0.filename })
        while existing.contains(candidate) {
            candidate = "\(safe)_\(suffix).mpt"
            suffix += 1
        }
        return candidate
    }
}

// MARK: - VaultRegistryError

enum VaultRegistryError: LocalizedError {
    case cannotDeleteLastVault

    var errorDescription: String? {
        switch self {
        case .cannotDeleteLastVault:
            return String(localized: "Cannot delete the last vault. Create another vault first.")
        }
    }
}
