import SwiftUI
import UIKit
import ImageIO

/// Process-wide cover cache: decoded images in memory (cost-limited), the
/// encoded bytes on disk, keyed by URL. Decoding downsamples to the size
/// asked for, so a 150-point cell never holds a 3000-pixel image.
@MainActor
final class CoverImageCache {
    static let shared = CoverImageCache()

    private let memory = NSCache<NSURL, UIImage>()
    private var inflight: [NSURL: Task<(UIImage?, Bool), Never>] = [:]
    /// Canonical cover URLs (without `width`/`format`) that returned HTTP 404
    /// this session, so repeated renders and preloads do not burst 404s.
    private var missingCovers: Set<URL> = []
    private let diskDirectory: URL
    /// Set by the app: the session covers are fetched with (demo mode and
    /// custom headers plug in here).
    var session: URLSession = .shared
    var extraHeaders: () -> [String: String] = { [:] }

    private init() {
        memory.totalCostLimit = 96 * 1024 * 1024
        let fm = FileManager.default
        let caches = (try? fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)) ?? fm.temporaryDirectory
        diskDirectory = caches.appendingPathComponent("Covers", isDirectory: true)
        try? fm.createDirectory(at: diskDirectory, withIntermediateDirectories: true)
    }

    func memoryHit(_ url: URL) -> UIImage? {
        memory.object(forKey: url as NSURL)
    }

    func isKnownMissing(_ url: URL) -> Bool {
        missingCovers.contains(CoverURL.canonical(url))
    }

    /// Memory, then disk (this size or any other cached size of the same
    /// cover). Synchronous; used where a cover must show immediately.
    func cached(_ url: URL, maxPixel: CGFloat = 1200) -> UIImage? {
        if let hit = memoryHit(url) { return hit }
        for candidate in [url] + CoverURL.siblings(of: url) {
            let file = diskURL(for: candidate)
            if let data = try? Data(contentsOf: file), let image = Self.decode(data, maxPixel: maxPixel) {
                Self.noteUse(of: file)
                memory.setObject(image, forKey: url as NSURL, cost: Self.cost(of: image))
                return image
            }
        }
        return nil
    }

    func load(_ url: URL, maxPixel: CGFloat = 1200) async -> UIImage? {
        if let hit = memoryHit(url) { return hit }
        let canonical = CoverURL.canonical(url)
        if missingCovers.contains(canonical) { return nil }
        let key = url as NSURL
        if let task = inflight[key] { return await task.value.0 }
        let disk = diskURL(for: url)
        let siblings = CoverURL.siblings(of: url).map(diskURL(for:))
        var request = URLRequest(url: url)
        for (name, value) in extraHeaders() { request.setValue(value, forHTTPHeaderField: name) }
        let session = self.session
        let task = Task.detached(priority: .utility) { () -> (UIImage?, Bool) in
            if let data = try? Data(contentsOf: disk), let image = Self.decode(data, maxPixel: maxPixel) {
                Self.noteUse(of: disk)
                return (image, false)
            }
            if let (data, response) = try? await session.data(for: request) {
                let status = (response as? HTTPURLResponse)?.statusCode
                if status == 404 { return (nil, true) }
                if status.map({ (200..<300).contains($0) }) ?? true,
                   let image = Self.decode(data, maxPixel: maxPixel) {
                    try? data.write(to: disk, options: .atomic)
                    return (image, false)
                }
            }
            // Offline or transient error: any other size of the same cover will do.
            for sibling in siblings {
                if let data = try? Data(contentsOf: sibling), let image = Self.decode(data, maxPixel: maxPixel) {
                    return (image, false)
                }
            }
            return (nil, false)
        }
        inflight[key] = task
        let (image, notFound) = await task.value
        inflight.removeValue(forKey: key)
        if let image {
            missingCovers.remove(canonical)
            memory.setObject(image, forKey: key, cost: Self.cost(of: image))
        } else if notFound {
            missingCovers.insert(canonical)
        }
        return image
    }

    /// Loads covers into memory ahead of display, a few at a time, from
    /// disk or the network. A view asking for one of them meanwhile joins
    /// the same load. The returned task finishes when every cover has
    /// loaded or failed.
    @discardableResult
    func preload(_ requests: [CoverRequest]) -> Task<Void, Never>? {
        var seen = Set<URL>()
        let pending = requests.filter {
            memoryHit($0.url) == nil && !isKnownMissing($0.url) && inflight[$0.url as NSURL] == nil && seen.insert($0.url).inserted
        }
        guard !pending.isEmpty else { return nil }
        return Task(priority: .utility) {
            var start = 0
            while start < pending.count {
                let batch = pending[start..<min(start + Self.preloadWidth, pending.count)]
                await withTaskGroup(of: Void.self) { group in
                    for request in batch {
                        group.addTask { _ = await self.load(request.url, maxPixel: request.maxPixel) }
                    }
                }
                start += Self.preloadWidth
            }
        }
    }

    /// Covers loaded at once by `preload`.
    static let preloadWidth = 4

    // MARK: Keeping the disk copy within bounds

    /// The most the covers on disk may take, and what a trim brings
    /// them down to. A cover is tens of kilobytes, but a large library
    /// seen at three sizes, and every cover that was ever replaced,
    /// add up, and nothing used to take any of them away.
    nonisolated static let diskLimit = 200 * 1024 * 1024
    nonisolated static let diskTarget = 150 * 1024 * 1024

    /// Once a launch, off the main thread: see `trim`.
    ///
    /// - Parameter covers: covers that are not to go whatever their
    ///   age, at any size: those of the books downloaded to be listened
    ///   to offline, where a cover removed could not be fetched again.
    func trimDisk(keeping covers: [URL]) {
        let directory = diskDirectory
        let kept = Set(covers.flatMap { [$0] + CoverURL.siblings(of: $0) }.map { diskURL(for: $0).lastPathComponent })
        Task.detached(priority: .background) { _ = Self.trim(directory, keeping: kept) }
    }

    /// Removes the covers used longest ago, those named in `kept`
    /// excepted, until those left are within `target`, when together
    /// they are over `limit`. A cover's file
    /// date is when it was fetched or last used (`noteUse`).
    ///
    /// - Returns: the bytes removed.
    @discardableResult
    nonisolated static func trim(_ directory: URL, limit: Int = diskLimit, target: Int = diskTarget, keeping kept: Set<String> = []) -> Int {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let files = ((try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? []).compactMap { url -> (URL, Int, Date)? in
            guard let values = try? url.resourceValues(forKeys: keys), let size = values.fileSize else { return nil }
            return (url, size, values.contentModificationDate ?? .distantPast)
        }
        var total = files.reduce(0) { $0 + $1.1 }
        guard total > limit else { return 0 }
        var removed = 0
        for (url, size, _) in files.sorted(by: { $0.2 < $1.2 }) where total > target && !kept.contains(url.lastPathComponent) {
            guard (try? fm.removeItem(at: url)) != nil else { continue }
            total -= size
            removed += size
        }
        return removed
    }

    /// Marks a cover on disk as used now, so a trim keeps it over one
    /// not looked at for longer. At most once a day for a file: a date
    /// a day out makes no difference to which covers go.
    nonisolated static func noteUse(of file: URL) {
        let now = Date()
        guard let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              now.timeIntervalSince(date) > 86_400 else { return }
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
    }

    func removeAll() {
        memory.removeAllObjects()
        missingCovers.removeAll()
        try? FileManager.default.removeItem(at: diskDirectory)
        try? FileManager.default.createDirectory(at: diskDirectory, withIntermediateDirectories: true)
    }

    private func diskURL(for url: URL) -> URL {
        var hash: UInt64 = 5381
        for byte in url.absoluteString.utf8 { hash = ((hash << 5) &+ hash) &+ UInt64(byte) }
        return diskDirectory.appendingPathComponent(String(hash, radix: 16)).appendingPathExtension("img")
    }

    private nonisolated static func cost(of image: UIImage) -> Int {
        Int(image.size.width * image.size.height * image.scale * image.scale * 4)
    }

    /// Downsampled decode with ImageIO: the full-size bitmap is never
    /// created.
    nonisolated static func decode(_ data: Data, maxPixel: CGFloat) -> UIImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options) else { return nil }
        let thumbOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(maxPixel, 64),
        ] as CFDictionary
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
