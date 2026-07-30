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
                print("[StoreManager] purchase succeeded: id=\(transaction.id) originalID=\(transaction.originalID) productID=\(transaction.productID) revocationDate=\(String(describing: transaction.revocationDate))")
                await transaction.finish()
                await updateEntitlement()
            case .userCancelled:
                print("[StoreManager] purchase cancelled by user")
            case .pending:
                print("[StoreManager] purchase pending (e.g. Ask to Buy)")
            @unknown default:
                print("[StoreManager] purchase returned unknown result")
            }
        } catch {
            print("[StoreManager] purchase threw: \(error)")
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
            print("[StoreManager] restore threw: \(error)")
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Entitlement

    func updateEntitlement() async {
        // Transaction.currentEntitlements was suspected, live (2026-07-30, local StoreKit Testing
        // on macOS), of returning empty immediately after purchase due to eventual-consistency lag
        // in the local test daemon — tested with up to 5 retries, which did NOT resolve it (all 5
        // came back empty), so this is not a timing issue; the actual cause is still unresolved
        // (suspected local StoreKit Testing daemon corruption, not app code — a full reboot was
        // being tried next). Kept at 2 attempts rather than removed entirely: cheap, harmless, and
        // still rules out a few-hundred-ms lag without the ~2s worst case the original 5 had.
        for attempt in 1...2 {
            var purchased = false
            var seenAny = false
            for await result in Transaction.currentEntitlements {
                switch result {
                case .verified(let tx):
                    seenAny = true
                    print("[StoreManager] currentEntitlements (attempt \(attempt)): verified id=\(tx.id) originalID=\(tx.originalID) productID=\(tx.productID) revocationDate=\(String(describing: tx.revocationDate)) expirationDate=\(String(describing: tx.expirationDate))")
                    if tx.productID == Self.syncYearlyID, tx.revocationDate == nil {
                        purchased = true
                    }
                case .unverified(let tx, let verificationError):
                    seenAny = true
                    print("[StoreManager] currentEntitlements (attempt \(attempt)): UNVERIFIED id=\(tx.id) productID=\(tx.productID) error=\(verificationError)")
                }
            }
            if !seenAny { print("[StoreManager] currentEntitlements (attempt \(attempt)): empty") }
            if purchased {
                print("[StoreManager] updateEntitlement -> isSyncPurchased=true (attempt \(attempt))")
                isSyncPurchased = true
                return
            }
            if attempt < 2 {
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
        print("[StoreManager] updateEntitlement -> isSyncPurchased=false (all 2 attempts empty)")
        isSyncPurchased = false
    }

    // MARK: - Live transaction updates

    private func observeTransactionUpdates() async {
        for await result in Transaction.updates {
            if case .verified(let tx) = result {
                print("[StoreManager] Transaction.updates: id=\(tx.id) productID=\(tx.productID) revocationDate=\(String(describing: tx.revocationDate))")
                await tx.finish()
                await updateEntitlement()
            }
        }
    }
}
