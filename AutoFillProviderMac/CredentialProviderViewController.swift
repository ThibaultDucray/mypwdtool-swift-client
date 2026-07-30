import AuthenticationServices
import SwiftUI
import CryptoKit

final class CredentialProviderViewController: ASCredentialProviderViewController {

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        // super.viewDidLoad() loads CredentialProviderViewController.xib — the
        // Xcode-template placeholder with "AutoFillProviderMac" label and sample
        // buttons. Remove those subviews so they neither show through nor intercept
        // events when our SwiftUI overlay is not yet embedded.
        view.subviews.forEach { $0.removeFromSuperview() }
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        DatabaseManager.shared.openSavedVault(readOnly: true)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        // The extension window must be key before SwiftUI can receive mouse / keyboard
        // events. Without this, every button in the embedded view is non-responsive.
        view.window?.makeKey()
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
        preferredContentSize = NSSize(width: 300, height: 360)
        embed(AutoFillUnlockView(
            onUnlock: onUnlock,
            onCancel: { [weak self] in
                DatabaseManager.shared.close()
                self?.extensionContext.cancelRequest(withError: ASExtensionError(.userCanceled))
            }
        ))
    }

    private func showList(host: String) {
        preferredContentSize = NSSize(width: 320, height: 480)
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
        return try? CryptoManager.decrypt(blob, key: key,
            aad: CryptoManager.aad(vaultID: vaultID, entryID: entry.id, fieldName: "password"))
    }

    private func embed<V: View>(_ swiftUIView: V) {
        // Remove view from superview before removing VC from parent, otherwise
        // AppKit raises a warning and can leave the view hierarchy in a bad state.
        children.forEach {
            $0.view.removeFromSuperview()
            $0.removeFromParent()
        }
        let host = NSHostingController(rootView: swiftUIView)
        // wantsLayer is required so the view draws its own background rather than
        // inheriting the transparent / vibrancy surface of the extension window.
        host.view.wantsLayer = true
        host.view.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        addChild(host)
        // Use Auto Layout so the hosted view always fills the container even if
        // view.bounds is still zero at the time embed() is called.
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        // Deferred so the window exists by the time these run.
        // makeKey: routes mouse/keyboard events to this window.
        // makeFirstResponder: routes those events into the SwiftUI host.
        DispatchQueue.main.async { [weak self, weak host] in
            guard let self, let host else { return }
            self.view.window?.makeKey()
            self.view.window?.makeFirstResponder(host)
        }
    }
}

private extension NSError {
    convenience init(_ code: ASExtensionError.Code) {
        self.init(domain: ASExtensionErrorDomain, code: code.rawValue)
    }
}
