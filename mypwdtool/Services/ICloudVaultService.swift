import Foundation

actor ICloudVaultService {
    static let shared = ICloudVaultService()

    /// Dossier "Documents/My Pwd Tool" dans le container iCloud Documents.
    func vaultFolderURL() throws -> URL {
        let token = FileManager.default.ubiquityIdentityToken
        print("[iCloud] ubiquityIdentityToken: \(token != nil ? "présent" : "nil → iCloud non connecté")")
        guard token != nil else {
            throw NSError(domain: "iCloud", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "iCloud n'est pas disponible (non connecté ou iCloud Drive désactivé)."])
        }

        let container = FileManager.default.url(forUbiquityContainerIdentifier: "iCloud.fr.tducray.mypwdtool")
        print("[iCloud] container URL: \(container?.path ?? "nil → container non provisionné")")
        guard let container = container else {
            throw NSError(domain: "iCloud", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Impossible d'accéder au container iCloud (vérifie iCloud Documents/capabilities)."])
        }

        let documents = container.appendingPathComponent("Documents", isDirectory: true)
        let folder = documents.appendingPathComponent("My Pwd Tool", isDirectory: true)

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// URL du fichier SQLite principal dans ce dossier.
    func vaultDatabaseURL(dbName: String) throws -> URL {
        try vaultFolderURL().appendingPathComponent(dbName, isDirectory: false)
    }
}
