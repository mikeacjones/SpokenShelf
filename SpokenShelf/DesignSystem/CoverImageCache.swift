import SwiftUI
import UIKit
import ImageIO

/// Process-wide cover cache: decoded images in memory (cost-limited), the
/// encoded bytes on disk, keyed by URL. Decoding downsamples to the size
/// asked for, so a 150-point cell never holds a 3000-pixel image.
@MainActor
final class CoverImageCache {
    static let shared = CoverImageCache()

    private final class MemoryKey: NSObject {
        let url: URL
        let bucket: Int

        init(url: URL, bucket: Int) {
            self.url = url
            self.bucket = bucket
        }

        override var hash: Int {
            var h = Hasher()
            h.combine(url)
            h.combine(bucket)
            return h.finalize()
        }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? MemoryKey else { return false }
            return bucket == other.bucket && url == other.url
        }
    }

    private struct InflightKey: Hashable {
        let url: URL
        let bucket: Int
    }

    private enum LoadOutcome {
        case hit(image: UIImage, cacheURL: URL, cacheBucket: Int)
        case network(image: UIImage)
        case notFound
        case failed
    }

    private let memory = NSCache<MemoryKey, UIImage>()
    private var inflight: [InflightKey: (id: UUID, task: Task<LoadOutcome, Never>)] = [:]
    /// Canonical cover URLs (without `width`/`format`) that returned HTTP 404
    /// this session, so repeated renders and preloads do not burst 404s.
    private var missingCovers: Set<URL> = []
    private let diskDirectory: URL
    private var keptCovers: Set<String> = []
    private var writesSinceTrim = 0
    private var trimTask: Task<Void, Never>?
    private static let trimWriteInterval = 50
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

    func memoryHit(_ url: URL, maxPixel: CGFloat? = nil) -> UIImage? {
        if let maxPixel {
            let minBucket = CoverURL.bucket(for: maxPixel)
            let minWidth = CoverURL.width(of: url) ?? minBucket
            let candidates = [url] + CoverURL.siblings(of: url, minWidth: minWidth).largerOrEqual
            for candidate in candidates {
                for bucket in CoverURL.buckets where bucket >= minBucket {
                    if let image = memory.object(forKey: MemoryKey(url: candidate, bucket: bucket)) {
                        return image
                    }
                }
            }
            return nil
        }
        for bucket in CoverURL.buckets.reversed() {
            if let image = memory.object(forKey: MemoryKey(url: url, bucket: bucket)) {
                return image
            }
        }
        return nil
    }

    func isKnownMissing(_ url: URL) -> Bool {
        missingCovers.contains(CoverURL.canonical(url))
    }

    /// Memory, then disk (this size or any other cached size of the same
    /// cover). Synchronous; used where a cover must show immediately.
    func cached(_ url: URL, maxPixel: CGFloat = 1200) -> UIImage? {
        if let hit = memoryHit(url, maxPixel: maxPixel) { return hit }
        let bucket = CoverURL.bucket(for: maxPixel)
        let requestedWidth = CoverURL.width(of: url) ?? bucket
        let siblings = CoverURL.siblings(of: url, minWidth: requestedWidth)
        for candidate in [url] + siblings.largerOrEqual {
            let file = diskURL(for: candidate)
            if let data = try? Data(contentsOf: file), let image = Self.decode(data, maxPixel: maxPixel) {
                Self.noteUse(of: file)
                memory.setObject(image, forKey: MemoryKey(url: url, bucket: bucket), cost: Self.cost(of: image))
                return image
            }
        }
        for (candidate, width) in siblings.smaller {
            let file = diskURL(for: candidate)
            if let data = try? Data(contentsOf: file), let image = Self.decode(data, maxPixel: maxPixel) {
                Self.noteUse(of: file)
                memory.setObject(image, forKey: MemoryKey(url: candidate, bucket: width), cost: Self.cost(of: image))
                return image
            }
        }
        return nil
    }

    func load(_ url: URL, maxPixel: CGFloat = 1200) async -> UIImage? {
        if let hit = memoryHit(url, maxPixel: maxPixel) { return hit }
        let canonical = CoverURL.canonical(url)
        if missingCovers.contains(canonical) { return nil }
        let bucket = CoverURL.bucket(for: maxPixel)
        let key = InflightKey(url: url, bucket: bucket)
        if let existing = inflight[key] {
            switch await existing.task.value {
            case .hit(let image, _, _), .network(let image): return image
            case .notFound, .failed: return nil
            }
        }
        let requestedWidth = CoverURL.width(of: url) ?? bucket
        let siblings = CoverURL.siblings(of: url, minWidth: requestedWidth)
        let disk = diskURL(for: url)
        let preferredFiles = [disk] + siblings.largerOrEqual.map(diskURL(for:))
        let fallbackFiles = siblings.smaller.map { (file: diskURL(for: $0.url), url: $0.url, width: $0.width) }
        var request = URLRequest(url: url)
        for (name, value) in extraHeaders() { request.setValue(value, forHTTPHeaderField: name) }
        let session = self.session
        let token = UUID()
        let task = Task.detached(priority: .utility) { () -> LoadOutcome in
            for file in preferredFiles {
                if Task.isCancelled { return .failed }
                if let data = try? Data(contentsOf: file), let image = Self.decode(data, maxPixel: maxPixel) {
                    Self.noteUse(of: file)
                    return .hit(image: image, cacheURL: url, cacheBucket: bucket)
                }
            }
            if Task.isCancelled { return .failed }
            if let (data, response) = try? await session.data(for: request) {
                if Task.isCancelled { return .failed }
                let status = (response as? HTTPURLResponse)?.statusCode
                if status == 404 { return .notFound }
                if status.map({ (200..<300).contains($0) }) ?? true,
                   let image = Self.decode(data, maxPixel: maxPixel) {
                    try? data.write(to: disk, options: .atomic)
                    return .network(image: image)
                }
            }
            // Offline or transient error: any other size of the same cover will do.
            for sibling in fallbackFiles {
                if Task.isCancelled { return .failed }
                if let data = try? Data(contentsOf: sibling.file), let image = Self.decode(data, maxPixel: maxPixel) {
                    return .hit(image: image, cacheURL: sibling.url, cacheBucket: sibling.width)
                }
            }
            return .failed
        }
        inflight[key] = (token, task)
        let outcome = await task.value
        if inflight[key]?.id == token {
            inflight.removeValue(forKey: key)
        }
        guard !task.isCancelled else { return nil }
        switch outcome {
        case .hit(let image, let cacheURL, let cacheBucket):
            missingCovers.remove(canonical)
            memory.setObject(image, forKey: MemoryKey(url: cacheURL, bucket: cacheBucket), cost: Self.cost(of: image))
            return image
        case .network(let image):
            missingCovers.remove(canonical)
            memory.setObject(image, forKey: MemoryKey(url: url, bucket: bucket), cost: Self.cost(of: image))
            writesSinceTrim += 1
            if writesSinceTrim >= Self.trimWriteInterval {
                writesSinceTrim = 0
                scheduleTrim()
            }
            return image
        case .notFound:
            missingCovers.insert(canonical)
            return nil
        case .failed:
            return nil
        }
    }

    /// Loads covers into memory ahead of display, a few at a time, from
    /// disk or the network. A view asking for one of them meanwhile joins
    /// the same load. The returned task finishes when every cover has
    /// loaded or failed.
    @discardableResult
    func preload(_ requests: [CoverRequest]) -> Task<Void, Never>? {
        var seen = Set<InflightKey>()
        let pending = requests.filter {
            let key = InflightKey(url: $0.url, bucket: CoverURL.bucket(for: $0.maxPixel))
            return memoryHit($0.url, maxPixel: $0.maxPixel) == nil
                && !isKnownMissing($0.url)
                && inflight[key] == nil
                && seen.insert(key).inserted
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
        keptCovers = Set(covers.flatMap { [$0] + CoverURL.siblings(of: $0) }.map { diskURL(for: $0).lastPathComponent })
        scheduleTrim()
    }

    private func scheduleTrim() {
        guard trimTask == nil else { return }
        let directory = diskDirectory
        let kept = keptCovers
        trimTask = Task.detached(priority: .background) {
            _ = Self.trim(directory, keeping: kept)
            await MainActor.run { [weak self] in
                self?.trimTask = nil
            }
        }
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
        for entry in inflight.values { entry.task.cancel() }
        inflight.removeAll()
        trimTask?.cancel()
        trimTask = nil
        writesSinceTrim = 0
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
