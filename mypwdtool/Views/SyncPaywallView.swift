import SwiftUI
import StoreKit

struct SyncPaywallView: View {

    /// Called after a successful purchase so the caller can proceed.
    var onPurchased: (() -> Void)?

    @StateObject private var store = StoreManager.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 32) {
                    header
                    featureList
                    purchaseButton
                    restoreButton
                    legalFooter
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 32)
            }
            .navigationTitle("Sync")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Not now") { dismiss() }
                }
            }
            .alert("Error", isPresented: Binding(
                get: { store.errorMessage != nil },
                set: { if !$0 { store.errorMessage = nil } }
            )) {
                Button("OK") { store.errorMessage = nil }
            } message: {
                Text(store.errorMessage ?? "")
            }
            .onChange(of: store.isSyncPurchased) { _, purchased in
                if purchased {
                    if let onPurchased {
                        // Caller is expected to transition its own sheet-presentation state
                        // (e.g. to a follow-up sheet) here — don't also call dismiss() below,
                        // since that would race the caller's own transition and could end up
                        // closing whatever the caller just opened instead of this paywall.
                        onPurchased()
                    } else {
                        dismiss()
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 400, idealWidth: 440, minHeight: 520)
        #endif
    }

    // MARK: - Header

    private var header: some View {
        VStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(LinearGradient(
                        colors: [Color(red: 0.33, green: 0.34, blue: 0.98),
                                 Color(red: 0.18, green: 0.55, blue: 0.98)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ))
                    .frame(width: 72, height: 72)
                Image(systemName: "arrow.triangle.2.circlepath.icloud")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(spacing: 6) {
                Text("MyPwdTool Sync")
                    .font(.title2.bold())
                Text("Keep your passwords in sync across all your devices — automatically, end‑to‑end encrypted.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
    }

    // MARK: - Features

    private var featureList: some View {
        VStack(alignment: .leading, spacing: 14) {
            featureRow(icon: "lock.icloud.fill", color: .blue,
                       title: "End-to-end encrypted",
                       detail: "The relay server never sees your passwords. Only your devices hold the key.")
            featureRow(icon: "server.rack", color: .indigo,
                       title: "Relay included",
                       detail: "No self-hosting needed. The relay is operated by the developer.")
            featureRow(icon: "laptopcomputer.and.iphone", color: .teal,
                       title: "iPhone, iPad, Mac, PC, ...",
                       detail: "One subscription covers all your devices.")
            featureRow(icon: "checkmark.shield.fill", color: .green,
                       title: "Everything else stays free",
                       detail: "All vault features, health audit, backups — always free.")
        }
        .padding(16)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
    }

    @ViewBuilder
    private func featureRow(icon: String, color: Color, title: LocalizedStringKey, detail: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 18))
                .foregroundStyle(color)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Purchase button

    @ViewBuilder
    private var purchaseButton: some View {
        Button {
            Task { await store.purchase() }
        } label: {
            Group {
                if store.isPurchasing {
                    ProgressView()
                        .tint(.white)
                } else {
                    Text(priceLabel)
                        .font(.headline)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
        }
        .buttonStyle(.borderedProminent)
        .disabled(store.isPurchasing || store.syncProduct == nil)
        .animation(.default, value: store.isPurchasing)
    }

    private var priceLabel: String {
        if let product = store.syncProduct {
            return String(format: String(localized: "Subscribe — %@ / year"), product.displayPrice)
        }
        return String(localized: "Subscribe")
    }

    // MARK: - Restore

    private var restoreButton: some View {
        Button {
            Task { await store.restore() }
        } label: {
            Text("Restore purchase")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .disabled(store.isPurchasing)
    }

    // MARK: - Legal footer

    private var legalFooter: some View {
        Text("Subscription auto-renews annually. Cancel any time in your App Store settings. Payment is charged to your Apple ID account at confirmation of purchase.")
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .multilineTextAlignment(.center)
    }
}
