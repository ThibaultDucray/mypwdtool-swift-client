import SwiftUI

// MARK: - DataProtectionView

struct DataProtectionView: View {

    private var deviceCount: Int {
        SyncManager.shared.isConfigured ? SyncStore.shared.peers.count + 1 : 1
    }

    private var syncConfigured: Bool { SyncManager.shared.isConfigured }

    private var syncStatusText: String {
        guard syncConfigured else {
            return String(localized: "Local only — sync not configured")
        }
        if deviceCount == 1 {
            return String(localized: "1 device in your sync group")
        }
        return String(format: String(localized: "%lld devices in your sync group"), deviceCount)
    }

    var body: some View {
        List {
            // MARK: Live status banner
            Section {
                HStack(spacing: 16) {
                    lockIcon
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Your vault is encrypted")
                            .font(.headline)
                        Text(syncStatusText)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 6)
            }

            // MARK: Crypto parameters
            Section("Cryptographic parameters") {
                row(icon: "key.fill", label: "Data encryption", value: "AES-256-GCM")
                row(icon: "function", label: "Key derivation", value: "PBKDF2-SHA256")
                row(icon: "repeat", label: "Iterations", value: "400 000")
                row(icon: "square.stack.3d.up", label: "Architecture", value: "DEK + KEK")
                row(icon: "tag", label: "Authenticated data", value: "vault · entry · field")
            }

            // MARK: On your devices
            Section {
                ProtectionBlock(
                    icon: "iphone.and.arrow.forward",
                    title: "On your devices",
                    items: [
                        "The local database is only stored on your device, never in the cloud.",
                        "Passwords and notes are encrypted locally before any synchronization or local storage.",
                        "The master password never leaves your device — not even to the relay server.",
                        "A unique Data Encryption Key (DEK) is derived at vault creation and never stored in plaintext.",
                        "Biometric unlock (Face ID / Touch ID) only releases the DEK from the local Secure Enclave — it does not transmit anything."
                    ]
                )
            }

            // MARK: During sync
            Section {
                ProtectionBlock(
                    icon: "arrow.triangle.2.circlepath",
                    title: "During synchronization",
                    items: [
                        "Synchronization is used to make your data available across devices, but it does not store it in the cloud.",
                        "Only encrypted ciphertext is transmitted over the network.",
                        "Each field is independently encrypted with its own authenticated context (vault ID · entry ID · field name), preventing cross-entry substitution attacks.",
                        "The relay server acts as a secured blind message queue — it sees only opaque binary blobs and message IDs."
                    ]
                )
            }

            // MARK: On the server
            Section {
                ProtectionBlock(
                    icon: "server.rack",
                    title: "On the relay server",
                    items: [
                        "The relay server stores no keys, no master password, and no plaintext.",
                        "It cannot reconstruct or read any entry, even with full database access (that it will never have).",
                        "Messages are deleted from the server once acknowledged by all recipients.",
                        "The relay server is a fully independant and cloud agnostic open source software. It is not tied to any specific vendor solution.",
                        "Its source code is public and can be reviewed at [github.com/ThibaultDucray/e2eerelay](https://github.com/ThibaultDucray/e2eerelay)."
                    ]
                )
            }

            // MARK: If a device is lost
            Section {
                ProtectionBlock(
                    icon: "lock.trianglebadge.exclamationmark",
                    title: "If a device is lost or stolen",
                    items: [
                        "Without the master password, the encrypted vault cannot be decrypted.",
                        "Biometric data (Face ID / Touch ID) is stored only in the device's Secure Enclave and cannot be extracted.",
                        "Changing your master password on any device re-wraps the encryption key — old copies become invalid.",
                        "Revoking a device from the sync group will delete the data on the device and prevent it from receiving any further data."
                    ]
                )
            }

            // MARK: What this app does not do
            Section {
                ProtectionBlock(
                    icon: "xmark.shield",
                    title: "What this app does not do",
                    items: [
                        "It does not send your master password, DEK, or plaintext passwords to any server.",
                        "It does not use a cloud for storage, it does not use proprietary relay services - the relay is open source.",
                        "It does not make absolute claims: security depends on your master password strength and device security."
                    ],
                    iconColor: .orange
                )
            }
        }
        .navigationTitle("How your data is protected")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    // MARK: - Helpers

    private var lockIcon: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12)
                .fill(LinearGradient(
                    colors: [Color(red: 0.18, green: 0.55, blue: 0.98),
                             Color(red: 0.33, green: 0.34, blue: 0.98)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                ))
                .frame(width: 48, height: 48)
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.white)
        }
    }

    private func row(icon: String, label: LocalizedStringKey, value: String) -> some View {
        HStack {
            Label(label, systemImage: icon)
            Spacer()
            Text(value)
                .foregroundStyle(.secondary)
                .font(.system(.body, design: .monospaced))
        }
    }
}

// MARK: - ProtectionBlock

private struct ProtectionBlock: View {
    let icon: String
    let title: LocalizedStringKey
    let items: [LocalizedStringKey]
    var iconColor: Color = .accentColor

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: icon)
                .font(.headline)
                .foregroundStyle(iconColor)

            VStack(alignment: .leading, spacing: 8) {
                ForEach(items.indices, id: \.self) { i in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(iconColor)
                            .padding(.top, 3)
                        Text(items[i])
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}
