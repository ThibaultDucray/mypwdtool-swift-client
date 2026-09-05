import SwiftUI
import UniformTypeIdentifiers

// MARK: - BackupFileDocument

struct BackupFileDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json, .data] }
    var data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

// MARK: - BackupView

struct BackupView: View {

    // MARK: Encrypted export
    @State private var encPassword        = ""
    @State private var encPasswordConfirm = ""

    // MARK: Plain export
    @State private var plainConfirmed = false

    // MARK: Shared file exporter (SwiftUI only supports one .fileExporter per view)
    @State private var exportDoc:      BackupFileDocument? = nil
    @State private var exportFilename  = ""
    @State private var showExporter    = false

    // MARK: Import
    @State private var showImporter       = false
    @State private var pendingImportData: Data? = nil
    @State private var pendingIsEncrypted = false
    @State private var showImportPassword = false
    @State private var importPassword     = ""

    // MARK: Feedback
    @State private var errorMessage:   String? = nil
    @State private var successMessage: String? = nil
    @State private var showFormatInfo  = false

    var body: some View {
        FieldForm {
            encryptedSection
            plainSection
            importSection
            formatSection
        }
        .navigationTitle("Backup & Export")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif

        // Single file exporter — SwiftUI silently ignores all but the last
        // .fileExporter modifier, so both export paths share this one.
        //
        // contentType: .data (not .json) deliberately — with .json, the save panel force-appends
        // a ".json" suffix onto any filename that doesn't already end in one it recognizes as
        // matching that type, so the encrypted export's "*.mptbak" defaultFilename came out as
        // "*.mptbak.json" (reported live, 2026-09-05). .data has no such enforced extension, so
        // defaultFilename is used exactly as given for both exports — a clean ".mptbak" for the
        // encrypted backup, ".json" (already correct) for the plain export.
        .fileExporter(
            isPresented: $showExporter,
            document: exportDoc ?? BackupFileDocument(data: Data()),
            contentType: .data,
            defaultFilename: exportFilename
        ) { result in
            if case .failure(let err) = result { errorMessage = err.localizedDescription }
            exportDoc = nil
        }

        // File importer
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.json, .data, .commaSeparatedText],
            allowsMultipleSelection: false
        ) { result in
            handleImportPicked(result: result)
        }

        // Import password sheet (for encrypted backups)
        .sheet(isPresented: $showImportPassword) {
            ImportPasswordSheet(
                onConfirm: { pwd in
                    showImportPassword = false
                    performImport(password: pwd)
                },
                onCancel: {
                    showImportPassword = false
                    pendingImportData  = nil
                }
            )
        }

        .alert("Error", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }

        .alert("Import complete", isPresented: Binding(
            get: { successMessage != nil },
            set: { if !$0 { successMessage = nil } }
        )) {
            Button("OK") { successMessage = nil }
        } message: {
            Text(successMessage ?? "")
        }
    }

    // MARK: - Encrypted export section

    @ViewBuilder
    private var encryptedSection: some View {
        FieldSection {
            SecureField("Password", text: $encPassword)
            SecureField("Confirm password", text: $encPasswordConfirm)
            Button {
                prepareEncryptedExport()
            } label: {
                Label("Export encrypted backup", systemImage: "lock.doc")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)
            .disabled(encPassword.isEmpty || encPassword != encPasswordConfirm)
        } header: {
            Label("Encrypted backup (.mptbak)", systemImage: "lock.doc")
        } footer: {
            Text("Protected with AES-256-GCM. You will need this password to restore.")
                .font(.caption)
        }
    }

    // MARK: - Plain export section

    @ViewBuilder
    private var plainSection: some View {
        FieldSection {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text("This file will contain **all your passwords in plain text**. Store it in a secure location immediately after export.")
                    .font(.caption)
            }
            Toggle("I understand this is an unencrypted file", isOn: $plainConfirmed)
            Button {
                preparePlainExport()
            } label: {
                Label("Export plain JSON", systemImage: "doc.plaintext")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)
            .disabled(!plainConfirmed)
        } header: {
            Label("Unencrypted export  (.json)", systemImage: "doc.plaintext")
        }
    }

    // MARK: - Import section

    @ViewBuilder
    private var importSection: some View {
        FieldSection {
            Button {
                showImporter = true
            } label: {
                Label("Import backup or export file", systemImage: "square.and.arrow.down")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Image(systemName: "tablecells")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("CSV — auto-detects Chrome, Firefox, Safari, 1Password, Bitwarden exports, or use:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text("Title, URL, Username, Password, Notes")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .padding(.vertical, 2)
        } header: {
            Label("Import", systemImage: "square.and.arrow.down")
        } footer: {
            Text("Accepts .mptbak (encrypted), .json (plain), and .csv. Existing entries are never overwritten.")
                .font(.caption)
        }
    }

    // MARK: - Format info section

    @ViewBuilder
    private var formatSection: some View {
        FieldSection {
            NavigationLink(destination: BackupFormatInfoView()) {
                HStack {
                    Label("About the backup format", systemImage: "info.circle")
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Actions

    private func prepareEncryptedExport() {
        do {
            let data = try BackupManager.exportEncrypted(password: encPassword)
            let date = isoDate()
            exportFilename = "mypwdtool-backup-\(date).mptbak"
            exportDoc      = BackupFileDocument(data: data)
            showExporter   = true
            SecurityEventLogger.shared.log(.backupExported, detail: "encrypted")
            encPassword        = ""
            encPasswordConfirm = ""
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func preparePlainExport() {
        do {
            let data = try BackupManager.exportPlain()
            exportFilename = "mypwdtool-export-\(isoDate()).json"
            exportDoc      = BackupFileDocument(data: data)
            showExporter   = true
            plainConfirmed = false
            SecurityEventLogger.shared.log(.backupExported, detail: "plain")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func isoDate() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }

    private func handleImportPicked(result: Result<[URL], Error>) {
        switch result {
        case .failure(let err):
            errorMessage = err.localizedDescription
        case .success(let urls):
            guard let url = urls.first else { return }
            do {
                _ = url.startAccessingSecurityScopedResource()
                defer { url.stopAccessingSecurityScopedResource() }
                let data = try Data(contentsOf: url)

                if url.pathExtension.lowercased() == "csv" {
                    performCSVImport(data: data)
                } else {
                    pendingImportData = data
                    if BackupManager.isEncrypted(data) {
                        pendingIsEncrypted = true
                        importPassword = ""
                        showImportPassword = true
                    } else {
                        pendingIsEncrypted = false
                        performImport(password: nil)
                    }
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func performCSVImport(data: Data) {
        guard let key = MasterPasswordManager.shared.key,
              let vaultID = DatabaseManager.shared.vaultID else {
            errorMessage = String(localized: "Vault locked")
            return
        }
        do {
            let result = try CSVImporter.importEntries(from: data, key: key, vaultID: vaultID)
            for entry in result.entries {
                try DatabaseManager.shared.insertEntry(entry)
                // Was missing entirely — CSV-imported entries never reached other synced
                // devices (reported live, 2026-09-05). The .mptbak/.json backup import path
                // already does this (see BackupManager.insertEntries below).
                SyncManager.shared.enqueueUpsert(entry)
            }
            SecurityEventLogger.shared.log(.csvImported, detail: "\(result.imported)")
            NotificationCenter.default.post(name: .databaseDidOpen, object: nil)
            PasswordHealthViewModel.runInBackground()
            var msg = "\(result.imported) entries imported."
            if result.totpImported > 0 { msg += " \(result.totpImported) with 2FA." }
            if result.skipped > 0      { msg += " \(result.skipped) rows skipped (empty)." }
            successMessage = msg
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func performImport(password: String?) {
        guard let data = pendingImportData else { return }
        pendingImportData = nil
        do {
            let result = try BackupManager.importBackup(from: data, password: password)
            SecurityEventLogger.shared.log(.backupImported,
                detail: "\(result.imported) imported, \(result.skipped) skipped")
            NotificationCenter.default.post(name: .databaseDidOpen, object: nil)
            PasswordHealthViewModel.runInBackground()
            successMessage = String(localized: "\(result.imported) entries imported, \(result.skipped) skipped.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - ImportPasswordSheet

private struct ImportPasswordSheet: View {
    let onConfirm: (String) -> Void
    let onCancel:  () -> Void

    @State private var password = ""

    var body: some View {
        NavigationStack {
            FieldForm {
                FieldSection {
                    SecureField("Backup password", text: $password)
                } footer: {
                    Text("Enter the password used when the backup was created.")
                        .font(.caption)
                }
            }
            .navigationTitle("Encrypted backup")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import") { onConfirm(password) }
                        .disabled(password.isEmpty)
                }
            }
        }
    }
}

// MARK: - BackupFormatInfoView

struct BackupFormatInfoView: View {

    var body: some View {
        FieldForm {
            FieldSection("Encrypted backup (.mptbak)") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("A standard JSON file with one AES-256-GCM encrypted field (`payload`). The key is derived from your password using PBKDF2-SHA256 (400 000 iterations). You can decrypt it with any language that supports these primitives — no special software needed.")
                        .font(.callout)
                    Text("Structure")
                        .font(.caption).bold().foregroundStyle(.secondary)
                    codeBlock("""
{
  "format":         "mypwdtool-backup",
  "version":        1,
  "created_at":     "2026-04-08T10:00:00Z",
  "entry_count":    42,
  "kdf_algorithm":  "PBKDF2_SHA256",
  "kdf_salt":       "<base64>",
  "kdf_iterations": 400000,
  "payload":        "<base64>"
}
""")
                    Text("payload bytes: `0x01 | nonce(12 B) | ciphertext | GCM tag(16 B)`")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("AAD (additional authenticated data): `mypwdtool-backup-v1`")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }

            FieldSection("Decrypt with Python") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Requires: `pip install cryptography`")
                        .font(.caption).foregroundStyle(.secondary)
                    codeBlock("""
import json, base64
from cryptography.hazmat.primitives.kdf.pbkdf2 import PBKDF2HMAC
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

env  = json.load(open("backup.mptbak"))
salt = base64.b64decode(env["kdf_salt"])
kdf  = PBKDF2HMAC(hashes.SHA256(), 32, salt,
                  env["kdf_iterations"])
key  = kdf.derive(b"your-master-password")

blob   = base64.b64decode(env["payload"])[1:]  # skip version byte
nonce  = blob[:12]
ct_tag = blob[12:]
aad    = b"mypwdtool-backup-v1"

data    = AESGCM(key).decrypt(nonce, ct_tag, aad)
entries = json.loads(data)["entries"]
print(json.dumps(entries, indent=2))
""")
                }
                .padding(.vertical, 4)
            }

            FieldSection("Plain export (.json)") {
                Text("Identical outer structure, but `payload` is replaced by a `vault_id` field and a cleartext `entries` array. Open with any text editor or `jq`.")
                    .font(.callout)
                    .padding(.vertical, 4)
            }

            FieldSection {
                VStack(alignment: .leading, spacing: 6) {
                    infoRow("Google Chrome / Edge", badge: "Auto", detail: "Settings → Passwords → Export. Columns: name, url, username, password.")
                    infoRow("Firefox", badge: "Auto", detail: "Lockwise → Export Logins. Columns: url, username, password.")
                    infoRow("Safari", badge: "Auto", detail: "Settings → Passwords → Export. Columns: Title, URL, Username, Password.")
                    infoRow("1Password", badge: "Auto", detail: "Export to 1PIF or CSV. Columns: Title, Website, Username, Password, Notes.")
                    infoRow("Bitwarden", badge: "Auto", detail: "Export → .csv. Columns: name, login_uri, login_username, login_password.")
                }
                .padding(.vertical, 4)
            } header: {
                Text("CSV auto-detected formats")
            } footer: {
                Text("All formats are detected automatically from the CSV header row. No configuration needed.")
                    .font(.caption)
            }

            FieldSection("Other formats") {
                VStack(alignment: .leading, spacing: 6) {
                    infoRow("KeePass (.kdbx)", detail: "Export to CSV from KeePass first, then import here.")
                    infoRow("Generic CSV", detail: "Any CSV with a header row containing: Title (or Name), URL, Username, Password, Notes.")
                }
                .padding(.vertical, 4)
            }
        }
        .navigationTitle("Backup format")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    @ViewBuilder
    private func codeBlock(_ text: String) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .padding(8)
        }
        .background(Color.secondary.opacity(0.08))
        .cornerRadius(6)
    }

    @ViewBuilder
    private func infoRow(_ title: String, badge: String? = nil, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(title).font(.callout).bold()
                if let badge {
                    Text(badge)
                        .font(.caption2).bold()
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
            }
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
    }
}
