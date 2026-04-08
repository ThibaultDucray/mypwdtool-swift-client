import SwiftUI

// MARK: - ActivityLogView

struct ActivityLogView: View {

    @State private var events: [SecurityEvent] = []
    @State private var details: [UUID: String] = [:]

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    var body: some View {
        Group {
            if events.isEmpty {
                ContentUnavailableView(
                    "No activity yet",
                    systemImage: "list.bullet.clipboard",
                    description: Text("Security events such as unlocks, entries and sync activity will appear here.")
                )
            } else {
                List {
                    ForEach(events) { event in
                        EventRow(event: event, detail: details[event.id],
                                 formatter: Self.dateFormatter)
                    }
                }
                #if os(iOS)
                .listStyle(.insetGrouped)
                #else
                .listStyle(.inset)
                #endif
            }
        }
        .navigationTitle("Activity Log")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear { load() }
    }

    private func load() {
        guard let loaded = try? DatabaseManager.shared.fetchSecurityEvents() else { return }
        events = loaded

        guard let key = MasterPasswordManager.shared.key,
              let vaultID = DatabaseManager.shared.vaultID else {
            // Fallback: show plaintext details for events logged without DEK
            for event in loaded {
                if let plain = event.detail { details[event.id] = plain }
            }
            return
        }

        for event in loaded {
            if let enc = event.encryptedDetail {
                let aad = CryptoManager.aad(vaultID: vaultID, entryID: event.id,
                                            fieldName: "security_event")
                if let plain = try? CryptoManager.decrypt(enc, key: key, aad: aad) {
                    details[event.id] = plain
                }
            } else if let plain = event.detail {
                details[event.id] = plain
            }
        }
    }
}

// MARK: - EventRow

private struct EventRow: View {
    let event: SecurityEvent
    let detail: String?
    let formatter: DateFormatter

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(event.type.tintColor.opacity(0.15))
                    .frame(width: 36, height: 36)
                Image(systemName: event.type.systemImage)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(event.type.tintColor)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(event.type.displayName)
                    .font(.system(size: 14, weight: .semibold))
                HStack(spacing: 6) {
                    Text(formatter.string(from: event.occurredAt))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    if let detail {
                        Text("·")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Text(detail)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                if let device = event.deviceName {
                    Text(device)
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer()
        }
        .padding(.vertical, 2)
    }
}
