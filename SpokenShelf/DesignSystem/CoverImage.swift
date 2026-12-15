import ShelfCore
import SwiftUI
import UIKit
import ShelfPhoneCore

/// Builds cover URLs. Covers are served without authentication and resized
/// by the server (`?width=&format=webp`), so a grid cell downloads a
/// thumbnail, not the original. Widths are bucketed so nearby sizes share
/// a cache entry.
enum CoverURL {
    static let buckets = [120, 240, 400, 600, 900, 1200]

    static func url(base: URL?, width points: CGFloat, scale: CGFloat = 3) -> URL? {
        guard let base else { return nil }
        let pixels = Int(points * scale)
        let width = buckets.first { $0 >= pixels } ?? buckets.last!
        guard var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return base }
        var items = comps.queryItems ?? []
        items.removeAll { $0.name == "width" || $0.name == "format" }
        items.append(URLQueryItem(name: "width", value: String(width)))
        items.append(URLQueryItem(name: "format", value: "webp"))
        comps.queryItems = items
        return comps.url
    }

    /// Strips resize parameters (`width`, `format`) so all size buckets of
    /// the same cover version share one canonical identity (e.g. for
    /// negative-caching HTTP 404 responses). Host, path, and freshness
    /// token (`ts`) are kept so address changes or updated covers get a
    /// distinct key.
    static func canonical(_ url: URL) -> URL {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        let others = (comps.queryItems ?? []).filter { $0.name != "width" && $0.name != "format" }
        comps.queryItems = others.isEmpty ? nil : others
        return comps.url ?? url
    }

    /// The requested `?width=` bucket of `url`, or `nil` for an unbucketed original URL.
    static func width(of url: URL) -> Int? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "width" })?.value.flatMap(Int.init)
    }

    /// Smallest bucket `>= pixels`, or the largest bucket if above `1200`.
    static func bucket(for pixels: CGFloat) -> Int {
        let target = Int(ceil(max(pixels, 0)))
        return buckets.first { $0 >= target } ?? buckets.last!
    }

    /// Siblings split into those with width `>= minWidth` (including unbucketed
    /// originals, smallest-sufficient bucket first) and smaller buckets.
    static func siblings(of url: URL, minWidth: Int) -> (largerOrEqual: [URL], smaller: [(url: URL, width: Int)]) {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return ([], []) }
        let others = (comps.queryItems ?? []).filter { $0.name != "width" && $0.name != "format" }
        var larger: [URL] = []
        var smaller: [(URL, Int)] = []
        for width in buckets where width >= minWidth {
            comps.queryItems = others + [URLQueryItem(name: "width", value: String(width)), URLQueryItem(name: "format", value: "webp")]
            if let candidate = comps.url, candidate != url { larger.append(candidate) }
        }
        comps.queryItems = others.isEmpty ? nil : others
        if let plain = comps.url, plain != url { larger.append(plain) }
        for width in buckets.reversed() where width < minWidth {
            comps.queryItems = others + [URLQueryItem(name: "width", value: String(width)), URLQueryItem(name: "format", value: "webp")]
            if let candidate = comps.url, candidate != url { smaller.append((candidate, width)) }
        }
        return (larger, smaller)
    }

    /// The same cover at any other cached size, for offline fallback.
    static func siblings(of url: URL) -> [URL] {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return [] }
        let others = (comps.queryItems ?? []).filter { $0.name != "width" && $0.name != "format" }
        var result: [URL] = []
        for width in buckets.reversed() {
            comps.queryItems = others + [URLQueryItem(name: "width", value: String(width)), URLQueryItem(name: "format", value: "webp")]
            if let candidate = comps.url, candidate != url { result.append(candidate) }
        }
        comps.queryItems = others.isEmpty ? nil : others
        if let plain = comps.url, plain != url { result.append(plain) }
        return result
    }
}

/// A book cover. Draws a cached image on the first frame when there is
/// one. Otherwise it stays a plain tile for a moment while the image
/// loads, and only shows the generated title cover when the image is slow
/// or missing, so a cover that is a few milliseconds away never flashes a
/// stand-in. Images are decoded at the displayed pixel size.
struct CoverImage: View {
    let url: URL?
    let title: String
    var cornerRadius: CGFloat = Radius.cover
    var dimmed = false

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { geo in
            CoverContent(baseURL: url, width: geo.size.width, scale: displayScale, title: title)
        }
        .aspectRatio(CoverSize.aspect, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        }
        .opacity(dimmed ? 0.45 : 1)
        .accessibilityHidden(true)
    }
}

private struct CoverContent: View {
    let baseURL: URL?
    let url: URL?
    let title: String
    let pixelSize: CGFloat

    @State private var image: UIImage?
    /// True once the image has failed or taken longer than `patience`.
    @State private var showsTitleCover = false
    @Environment(\.theme) private var theme

    /// How long a loading cover stays a plain tile before the title cover
    /// stands in.
    static let patience: Duration = .milliseconds(300)

    init(baseURL: URL?, width: CGFloat, scale: CGFloat, title: String) {
        self.baseURL = baseURL
        let resolved = width > 0 ? CoverURL.url(base: baseURL, width: width, scale: scale) : nil
        self.url = resolved
        self.title = title
        self.pixelSize = width * scale
        let hit = resolved.flatMap { CoverImageCache.shared.memoryHit($0, maxPixel: width * scale) }
        _image = State(initialValue: hit)
        _showsTitleCover = State(initialValue: baseURL == nil || (hit == nil && resolved.map(CoverImageCache.shared.isKnownMissing) == true))
    }

    var body: some View {
        let displayed = image ?? url.flatMap { CoverImageCache.shared.memoryHit($0, maxPixel: pixelSize) }
        ZStack {
            if let displayed {
                Image(uiImage: displayed).resizable().scaledToFill().transition(.opacity)
            } else if showsTitleCover {
                TitleCover(title: title).transition(.opacity)
            } else {
                theme?.surface.color ?? Color(.secondarySystemFill)
            }
        }
        .task(id: url) {
            guard let url else {
                if baseURL == nil {
                    image = nil
                    showsTitleCover = true
                }
                return
            }
            if let hit = CoverImageCache.shared.memoryHit(url, maxPixel: pixelSize) {
                if image !== hit { image = hit }
                return
            }
            if CoverImageCache.shared.isKnownMissing(url) {
                image = nil
                showsTitleCover = true
                return
            }
            let patience = Task {
                try? await Task.sleep(for: Self.patience)
                if !Task.isCancelled, image == nil { withAnimation(.easeOut(duration: 0.2)) { showsTitleCover = true } }
            }
            let loaded = await CoverImageCache.shared.load(url, maxPixel: pixelSize)
            patience.cancel()
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                if let loaded { image = loaded } else { image = nil; showsTitleCover = true }
            }
        }
    }
}

/// The cover drawn when there is no image: the title on a colour field
/// derived from it.
struct TitleCover: View {
    let title: String

    private var colors: (Color, Color) {
        var h: UInt64 = 5381
        for byte in title.utf8 { h = (h &* 33) &+ UInt64(byte) }
        let hue = Double((h >> 8) & 0xFFFF) / 65535.0
        return (Color(hue: hue, saturation: 0.42, brightness: 0.58),
                Color(hue: (hue + 0.08).truncatingRemainder(dividingBy: 1), saturation: 0.5, brightness: 0.36))
    }

    var body: some View {
        GeometryReader { geo in
            LinearGradient(colors: [colors.0, colors.1], startPoint: .topLeading, endPoint: .bottomTrailing)
                .overlay {
                    Text(title)
                        .font(.system(size: max(10, min(geo.size.width / 7, 28)), weight: .semibold, design: .serif))
                        .foregroundStyle(.white.opacity(0.92))
                        .multilineTextAlignment(.center)
                        .minimumScaleFactor(0.5)
                        .padding(geo.size.width * 0.08)
                }
        }
    }
}
