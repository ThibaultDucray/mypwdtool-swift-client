import SwiftUI

// MARK: - FaviconService

actor FaviconService {

    static let shared = FaviconService()
    private init() {}

    /// In-memory cache: domain → raw image data
    private var cache: [String: Data] = [:]
    /// Deduplication: avoid parallel fetches for the same domain
    private var inflight: [String: Task<Data?, Never>] = [:]

    // MARK: - Public API

    /// Returns cached/stored favicon data for `domain`, fetching from network if needed.
    func faviconData(for domain: String) async -> Data? {
        if let cached = cache[domain] { return cached }

        // Check DB (on main actor where DatabaseManager lives)
        if let stored = await MainActor.run(body: { DatabaseManager.shared.fetchFavicon(domain: domain) }) {
            cache[domain] = stored
            return stored
        }

        // Deduplicate concurrent requests for the same domain
        if let existing = inflight[domain] { return await existing.value }

        let task = Task<Data?, Never> { await self.fetch(domain: domain) }
        inflight[domain] = task
        let result = await task.value
        inflight.removeValue(forKey: domain)
        return result
    }

    // MARK: - Private

    private func fetch(domain: String) async -> Data? {
        // DuckDuckGo favicon service — privacy-friendly, no Google dependency
        let urlString = "https://icons.duckduckgo.com/ip3/\(domain).ico"
        guard let url = URL(string: urlString) else { return nil }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse,
                  http.statusCode == 200,
                  data.count > 64 else { return nil }   // skip empty/placeholder responses
            cache[domain] = data
            await MainActor.run { try? DatabaseManager.shared.storeFavicon(domain: domain, data: data) }
            return data
        } catch {
            return nil
        }
    }
}

// MARK: - FaviconView

struct FaviconView: View {
    let domain: String?
    var fallbackSystemImage: String = "key.fill"
    var size: CGFloat = 32

    @State private var imageData: Data?

    var body: some View {
        Group {
            if let data = imageData, let img = makeImage(data) {
                img
                    .resizable()
                    .scaledToFit()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.22))
            } else {
                Image(systemName: fallbackSystemImage)
                    .font(.system(size: size * 0.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
            }
        }
        .task(id: domain) {
            guard let domain else { imageData = nil; return }
            imageData = await FaviconService.shared.faviconData(for: domain)
        }
    }

    #if os(iOS)
    private func makeImage(_ data: Data) -> Image? {
        UIImage(data: data).map { Image(uiImage: $0) }
    }
    #else
    private func makeImage(_ data: Data) -> Image? {
        NSImage(data: data).map { Image(nsImage: $0) }
    }
    #endif
}
