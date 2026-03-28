import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

struct VaultSetupView: View {

    @EnvironmentObject private var db: DatabaseManager
    @State private var errorMessage: String?
    @State private var showFileImporter = false
    #if os(iOS)
    @State private var showFolderPicker = false
    #endif

    var body: some View {
        VStack(spacing: 28) {
            Spacer()

            Image("Logo")
                .resizable()
                .scaledToFit()
                .frame(width: 100, height: 100)

            Text("Bienvenue dans My Pwd Tool")
                .font(.title2.bold())

            Text("Créez un nouveau vault ou ouvrez-en un existant. Stockez-le dans un dossier synchronisé (iCloud Drive, Dropbox…) pour y accéder sur plusieurs appareils.")
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
                .padding(.horizontal, 32)

            if let err = errorMessage {
                Text(err)
                    .foregroundColor(.red)
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }

            VStack(spacing: 12) {
                Button("Créer un nouveau vault…") {
                    errorMessage = nil
                    #if os(macOS)
                    createWithSavePanel()
                    #else
                    showFolderPicker = true
                    #endif
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .frame(maxWidth: .infinity)

                Button("Ouvrir un vault existant…") {
                    errorMessage = nil
                    showFileImporter = true
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 40)

            Spacer()
        }
        .frame(maxWidth: 480)
        .padding()
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [UTType(filenameExtension: "mpt") ?? .data],
            allowsMultipleSelection: false
        ) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            // Start security-scoped access while we have the powerbox URL.
            // DatabaseManager will adopt it and stop it in close().
            _ = url.startAccessingSecurityScopedResource()
            openVault(at: url)
        }
        #if os(iOS)
        .sheet(isPresented: $showFolderPicker) {
            FolderPicker { folderURL in
                showFolderPicker = false
                let fileURL = folderURL.appendingPathComponent("mptvault.mpt")
                openVault(at: fileURL, folderURL: folderURL)
            }
        }
        #endif
    }

    private func openVault(at url: URL, folderURL: URL? = nil) {
        do {
            try DatabaseManager.shared.createVault(at: url, folderURL: folderURL)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    #if os(macOS)
    private func createWithSavePanel() {
        let panel = NSSavePanel()
        panel.title = "Créer un nouveau vault"
        panel.message = "Choisissez l'emplacement. Utilisez un dossier cloud (iCloud Drive, Dropbox…) pour synchroniser vos mots de passe sur plusieurs appareils."
        panel.nameFieldStringValue = "mptvault.mpt"
        panel.allowedContentTypes = [UTType(filenameExtension: "mpt") ?? .data]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openVault(at: url)
    }
    #endif
}

// MARK: - iOS Folder Picker

#if os(iOS)
private struct FolderPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        init(onPick: @escaping (URL) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else { return }
            // Start security-scoped access for the folder — caller is responsible
            // for stopping it after the vault is created.
            _ = url.startAccessingSecurityScopedResource()
            onPick(url)
        }
    }
}
#endif
