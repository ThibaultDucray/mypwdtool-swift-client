import AuthenticationServices
import SwiftUI
import CryptoKit

final class CredentialProviderViewController: ASCredentialProviderViewController {

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        DatabaseManager.shared.openSavedVault(readOnly: true)
    }

    // MARK: - Credential list

    override func prepareCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier]) {
        let host = serviceIdentifiers
            .first
            .flatMap { URL(string: $0.identifier)?.host ?? $0.identifier }
            ?? ""

        if MasterPasswordManager.shared.isUnlocked {
            showList(host: host)
        } else {
            showUnlock { [weak self] in self?.showList(host: host) }
        }
    }

    // MARK: - Quick-type autofill (no UI)

    override func provideCredentialWithoutUserInteraction(
        for credentialIdentity: ASPasswordCredentialIdentity
    ) {
        if MasterPasswordManager.shared.isUnlocked,
           let credential = resolveCredential(for: credentialIdentity) {
            extensionContext.completeRequest(withSelectedCredential: credential)
            return
        }
        extensionContext.cancelRequest(withError: ASExtensionError(.userInteractionRequired))
    }

    // MARK: - Interactive autofill

    override func prepareInterfaceToProvideCredential(
        for credentialIdentity: ASPasswordCredentialIdentity
    ) {
        showUnlock { [weak self] in
            guard let self else { return }
            if let credential = self.resolveCredential(for: credentialIdentity) {
                self.extensionContext.completeRequest(withSelectedCredential: credential)
            } else {
                self.extensionContext.cancelRequest(
                    withError: ASExtensionError(.credentialIdentityNotFound))
            }
        }
    }

    override func prepareInterfaceForExtensionConfiguration() {
        extensionContext.completeExtensionConfigurationRequest()
    }

    // MARK: - Private

    private func showUnlock(onUnlock: @escaping () -> Void) {
        embed(AutoFillUnlockView(
            onUnlock: onUnlock,
            onCancel: { [weak self] in
                DatabaseManager.shared.close()
                self?.extensionContext.cancelRequest(withError: ASExtensionError(.userCanceled))
            }
        ))
    }

    private func showList(host: String) {
        embed(AutoFillCredentialListView(
            host: host,
            onSelect: { [weak self] entry in self?.provide(entry: entry) },
            onCancel: { [weak self] in
                DatabaseManager.shared.close()
                self?.extensionContext.cancelRequest(withError: ASExtensionError(.userCanceled))
            }
        ))
    }

    private func provide(entry: Entry) {
        guard
            let key    = MasterPasswordManager.shared.key,
            let encPwd = entry.encryptedPassword,
            let pwd    = decryptPassword(encPwd, entry: entry, key: key)
        else {
            DatabaseManager.shared.close()
            extensionContext.cancelRequest(
                withError: ASExtensionError(.credentialIdentityNotFound))
            return
        }
        SecurityEventLogger.shared.log(.passwordRevealed, detail: entry.name)
        let user = (entry.username?.isEmpty == false) ? entry.username! : entry.name
        let credential = ASPasswordCredential(user: user, password: pwd)
        DatabaseManager.shared.close()
        extensionContext.completeRequest(withSelectedCredential: credential)
    }

    private func resolveCredential(
        for identity: ASPasswordCredentialIdentity
    ) -> ASPasswordCredential? {
        guard
            let key     = MasterPasswordManager.shared.key,
            let idStr   = identity.recordIdentifier,
            let entryId = UUID(uuidString: idStr),
            let entries = try? DatabaseManager.shared.fetchActiveEntries(),
            let entry   = entries.first(where: { $0.id == entryId }),
            let encPwd  = entry.encryptedPassword,
            let pwd     = decryptPassword(encPwd, entry: entry, key: key)
        else { return nil }
        SecurityEventLogger.shared.log(.passwordRevealed, detail: entry.name)
        let user = (entry.username?.isEmpty == false) ? entry.username! : entry.name
        return ASPasswordCredential(user: user, password: pwd)
    }

    private func decryptPassword(_ blob: String, entry: Entry, key: SymmetricKey) -> String? {
        guard let vaultID = DatabaseManager.shared.vaultID else { return nil }
        //
        do {
            let s = try CryptoManager.decrypt(blob, key: key, aad: CryptoManager.aad(vaultID: vaultID, entryID: entry.id, fieldName: "password"))
            return s
        } catch let e {
            print(e)
        }
        return nil
        //return try? CryptoManager.decrypt(blob, key: key,
        //    aad: CryptoManager.aad(vaultID: vaultID, entryID: entry.id, fieldName: "password"))
    }

    private func embed<V: View>(_ swiftUIView: V) {
        children.forEach {
            $0.willMove(toParent: nil)
            $0.view.removeFromSuperview()
            $0.removeFromParent()
        }
        let host = UIHostingController(rootView: swiftUIView)
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }
}

private extension NSError {
    convenience init(_ code: ASExtensionError.Code) {
        self.init(domain: ASExtensionErrorDomain, code: code.rawValue)
    }
}
