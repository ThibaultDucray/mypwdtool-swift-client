import SwiftUI
import CoreImage.CIFilterBuiltins
import Combine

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
    @Environment(\.dismiss) private var dismiss

    @State private var showCreate = false
    @State private var showJoin   = false
    @State private var showAddDevice = false     // show pairing code for an already-registered device
    @State private var showDisableConfirm = false
    @State private var errorMessage: String?

    var body: some View {
        Form {
            if manager.isConfigured {
                configuredSections
            } else {
                unconfiguredSection
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Synchronisation")
#if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
#endif
        .sheet(isPresented: $showCreate) {
            SyncCreateGroupView()
        }
        .sheet(isPresented: $showJoin) {
            SyncJoinGroupView()
        }
        .sheet(isPresented: $showAddDevice) {
            SyncShowPairingCodeView()
        }
        .confirmationDialog(
            "Désactiver la synchronisation ?",
            isPresented: $showDisableConfirm,
            titleVisibility: .visible
        ) {
            Button("Désactiver", role: .destructive) { disableSync() }
            Button("Annuler", role: .cancel) {}
        } message: {
            Text("Cet appareil sera désenregistré du serveur. Les données locales ne seront pas supprimées.")
        }
        .alert("Erreur", isPresented: Binding(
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
        Section {
            Button {
                showCreate = true
            } label: {
                Label("Créer un groupe de synchronisation", systemImage: "plus.circle")
            }

            Button {
                showJoin = true
            } label: {
                Label("Rejoindre un groupe existant", systemImage: "qrcode.viewfinder")
            }
        } header: {
            Text("Synchronisation entre appareils")
        } footer: {
            Text("La synchronisation chiffre toutes les données de bout en bout. Le serveur ne peut jamais lire vos mots de passe.")
        }
    }

    // MARK: - Configured

    private var configuredSections: some View {
        let store = SyncStore.shared
        return Group {
            Section("Cet appareil") {
                LabeledContent("Nom", value: store.deviceName)
                LabeledContent("Serveur", value: store.serverURL)
            }

            Section("Appareils couplés") {
                let peers = store.peers
                if peers.isEmpty {
                    Text("Aucun appareil couplé")
                        .foregroundColor(.secondary)
                } else {
                    ForEach(peers) { peer in
                        Label(peer.deviceName, systemImage: "laptopcomputer.and.iphone")
                    }
                }
            }

            Section {
                Button {
                    showAddDevice = true
                } label: {
                    Label("Ajouter un appareil…", systemImage: "qrcode")
                }
            } footer: {
                Text("Montre le code de couplage à scanner sur le nouvel appareil.")
            }

            Section {
                Button(role: .destructive) {
                    showDisableConfirm = true
                } label: {
                    Label("Désactiver la synchronisation", systemImage: "xmark.circle")
                }
                .disabled(manager.isBusy)
            }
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
}

// MARK: - SyncCreateGroupView

struct SyncCreateGroupView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var manager = SyncManager.shared

    #if DEBUG
    @State private var serverURL   = "http://localhost:8080/relay/v3"
    #else
    @State private var serverURL   = "https://trouverundomaine/relay/v3"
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
        Form {
            Section {
                Text(serverURL)
            } header: {
                Text("URL du serveur relay")
            }

            Section {
                #if os(iOS)
                TextField("Mon iPhone", text: $deviceName)
                #else
                TextField("Mon Macbook", text: $deviceName)
                #endif
            } header: {
                Text("Nom de cet appareil")
            }

            if let err = errorMessage {
                Section {
                    Text(err).foregroundColor(.red).font(.caption)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Créer un groupe")
#if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
#endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Annuler") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                if manager.isBusy {
                    ProgressView()
                } else {
                    Button("Créer") { createGroup() }
                        .disabled(serverURL.isEmpty || deviceName.isEmpty)
                }
            }
        }
    }

    // MARK: Pairing code display

    private func pairingCodeDisplay(code: String) -> some View {
        ScrollView {
            VStack(spacing: 24) {
                Text("Groupe créé")
                    .font(.title2.bold())

                Text("Sur l'autre appareil, allez dans Paramètres › Synchronisation › Rejoindre et scannez ce code ou collez-le.")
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
                    Label("Copier le code", systemImage: "doc.on.doc")
                }
                .buttonStyle(.bordered)
            }
            .padding()
        }
        .navigationTitle("Code de couplage")
#if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
#endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Fermer") { dismiss() }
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

    @State private var pairingCode = ""
    @State private var deviceName  = defaultDeviceName()
    @State private var errorMessage: String?
    @State private var didJoin = false

    var body: some View {
        NavigationStack {
            if didJoin {
                successView
            } else {
                joinForm
            }
        }
    }

    private var joinForm: some View {
        Form {
            Section {
                TextField("Mon iPhone", text: $deviceName)
            } header: {
                Text("Nom de cet appareil")
            }

            Section {
                TextField("Collez le code de couplage ici…", text: $pairingCode, axis: .vertical)
                    .lineLimit(4...8)
                    .font(.system(.caption, design: .monospaced))
                    .autocapitalizationNever()
                    .autocorrectionDisabled()
            } header: {
                Text("Code de couplage")
            } footer: {
                Text("Obtenez ce code depuis Paramètres › Synchronisation › Ajouter un appareil sur l'appareil déjà configuré.")
            }

            if let err = errorMessage {
                Section {
                    Text(err).foregroundColor(.red).font(.caption)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Rejoindre un groupe")
#if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
#endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Annuler") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                if manager.isBusy {
                    ProgressView()
                } else {
                    Button("Rejoindre") { joinGroup() }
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
            Text("Couplage réussi")
                .font(.title2.bold())
            Text("Cet appareil synchronisera automatiquement vos données chiffrées.")
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
        }
        .padding()
        .navigationTitle("Couplage réussi")
#if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
#endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Fermer") { dismiss() }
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

    var body: some View {
        NavigationStack {
            Group {
                if let code = pairingCode {
                    ScrollView {
                        VStack(spacing: 24) {
                            Text("Sur le nouvel appareil, allez dans Paramètres › Synchronisation › Rejoindre et scannez ce code ou collez-le.")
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
                                Label("Copier le code", systemImage: "doc.on.doc")
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding()
                    }
                } else if let err = errorMessage {
                    ContentUnavailableView(err, systemImage: "exclamationmark.triangle")
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("Ajouter un appareil")
#if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
#endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fermer") { dismiss() }
                }
            }
            .task {
                do {
                    pairingCode = try SyncManager.shared.currentPairingCode()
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
