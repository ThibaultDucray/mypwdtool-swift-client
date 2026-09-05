import Foundation
import Combine

/// Owns the "Check all breaches" HIBP scan on an app-level singleton scope instead of
/// `PasswordHealthViewModel` (a view-owned `@StateObject`) — previously closing Password Health
/// (navigating away, or the sheet/window closing) deallocated the view model and cancelled an
/// in-progress scan along with it. Only the explicit Stop action should cancel it. Reopening
/// Password Health mid-scan now shows live progress again by observing this singleton directly,
/// the same fix already applied to the Kotlin desktop/Android clients (PasswordHealthController).
@MainActor
final class BreachCheckService: ObservableObject {
    static let shared = BreachCheckService()
    private init() {}

    @Published private(set) var isChecking = false
    @Published private(set) var progress = 0
    @Published private(set) var total = 0

    private var task: Task<Void, Never>?

    /// [onEachResult] fires after every entry's result is saved, so an open Password Health
    /// screen can refresh its list live; a screen navigated away from simply never calls it
    /// until reopened.
    func checkAllBreaches(
        candidates: [(entryID: UUID, entryName: String, encryptedPwd: String)],
        onEachResult: @escaping (UUID, Int) -> Void
    ) {
        if isChecking {
            task?.cancel()
            isChecking = false
            return
        }
        guard let key = MasterPasswordManager.shared.key,
              let vaultID = DatabaseManager.shared.vaultID,
              !candidates.isEmpty
        else { return }

        isChecking = true
        progress = 0
        total = candidates.count

        task = Task { [weak self] in
            guard let self else { return }
            for (idx, candidate) in candidates.enumerated() {
                guard !Task.isCancelled else { break }

                let aad = CryptoManager.aad(vaultID: vaultID, entryID: candidate.entryID, fieldName: "password")
                guard let plain = try? CryptoManager.decrypt(candidate.encryptedPwd, key: key, aad: aad) else {
                    let p = idx + 1
                    await MainActor.run { self.progress = p }
                    continue
                }

                let count: Int
                do {
                    count = try await HIBPService.checkPassword(plain)
                } catch {
                    count = 0
                }

                let p = idx + 1
                await MainActor.run {
                    DatabaseManager.shared.saveHIBPResult(for: candidate.entryID, breachCount: count)
                    onEachResult(candidate.entryID, count)
                    if count > 0 {
                        SecurityEventLogger.shared.log(.breachedPasswordFound, detail: candidate.entryName)
                    }
                    self.progress = p
                }

                // 700 ms between requests — HIBP rate limit is ~1.5 req/s
                try? await Task.sleep(for: .milliseconds(700))
            }
            await MainActor.run { self.isChecking = false }
        }
    }
}
