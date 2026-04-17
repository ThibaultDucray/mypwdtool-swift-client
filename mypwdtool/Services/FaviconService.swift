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

// MARK: - Named colors

extension Color {
    /// Neutral background used behind favicons — matches the system button fill (#E4E4E4).
    static let faviconBackground = Color(red: 0.894, green: 0.894, blue: 0.894)
}

// MARK: - FaviconView

/// Renders a favicon when available, or a gradient tile with a system icon as fallback.
/// The background switches automatically: gradient when no favicon, `faviconBackground` when loaded.
struct FaviconView: View {
    let domain: String?
    /// System image name used when no favicon is available.
    var fallbackSystemImage: String = "key.fill"
    /// Gradient colours for the fallback tile (start, end).
    var gradientColors: (Color, Color) = (
        Color(red: 0.33, green: 0.34, blue: 0.98),
        Color(red: 0.18, green: 0.55, blue: 0.98)
    )
    var size: CGFloat = 32

    @State private var imageData: Data?

    private var cornerRadius: CGFloat { size * 0.25 }

    var body: some View {
        ZStack {
            // Background: grey when favicon loaded, gradient otherwise
            if imageData != nil {
                Color.faviconBackground
            } else {
                LinearGradient(
                    colors: [gradientColors.0, gradientColors.1],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }

            // Content: favicon image or system icon
            if let data = imageData, let img = makeImage(data) {
                img
                    .resizable()
                    .scaledToFit()
                    .padding(size * 0.1)   // slight inset so favicons don't bleed to edges
            } else {
                Image(systemName: fallbackSystemImage)
                    .font(.system(size: size * 0.5, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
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
