import StoreKit
import Combine

// MARK: - StoreManager

@MainActor
final class StoreManager: ObservableObject {

    static let shared = StoreManager()

    /// The App Store Connect product ID for the annual sync subscription.
    static let syncYearlyID = "fr.tducray.mypwdtool.subscription.yearly"

    @Published var syncProduct: Product?
    @Published var isSyncPurchased = false
    @Published var isPurchasing    = false
    @Published var errorMessage: String?

    private var updatesTask: Task<Void, Never>?

    private init() {
        updatesTask = Task { await observeTransactionUpdates() }
        Task {
            await loadProducts()
            await updateEntitlement()
        }
    }

    deinit { updatesTask?.cancel() }

    // MARK: - Load products

    func loadProducts() async {
        do {
            let products = try await Product.products(for: [Self.syncYearlyID])
            syncProduct = products.first
        } catch {
            // Products may not be available in sandbox/TestFlight; not fatal.
            print("[StoreManager] loadProducts error: \(error)")
        }
    }

    // MARK: - Purchase

    func purchase() async {
        guard let product = syncProduct else { return }
        isPurchasing = true
        errorMessage = nil
        defer { isPurchasing = false }
        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                let transaction = try verification.payloadValue
                await transaction.finish()
                await updateEntitlement()
            case .userCancelled:
                break
            case .pending:
                break
            @unknown default:
                break
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Restore

    func restore() async {
        isPurchasing = true
        errorMessage = nil
        defer { isPurchasing = false }
        do {
            try await AppStore.sync()
            await updateEntitlement()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Entitlement

    func updateEntitlement() async {
        var purchased = false
        for await result in Transaction.currentEntitlements {
            if case .verified(let tx) = result,
               tx.productID == Self.syncYearlyID,
               tx.revocationDate == nil {
                purchased = true
                break
            }
        }
        isSyncPurchased = purchased
    }

    // MARK: - Live transaction updates

    private func observeTransactionUpdates() async {
        for await result in Transaction.updates {
            if case .verified(let tx) = result {
                await tx.finish()
                await updateEntitlement()
            }
        }
    }
}
