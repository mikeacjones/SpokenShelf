import CryptoKit
import Foundation

/// What the storage screen shows for one downloaded book.
public struct DownloadStorageItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let author: String
    public let status: DownloadRecord.Status
    /// Space the book's files take on disk.
    public let bytes: Int64
    public let lastPlayedAt: Date?
    public let completedAt: Date?
}

/// Space used by downloads and left on the device.
public struct DownloadStorageSummary: Hashable, Sendable {
    /// Allocated size of everything in the downloads folder, including
    /// `downloads.json` and resume data.
    public let totalBytes: Int64
    /// Free space for important data on the device, nil when unknown.
    public let freeBytes: Int64?
    /// One row per record, largest first.
    public let books: [DownloadStorageItem]
}

/// What a launch-time orphan sweep removed.
public struct OrphanSweepResult: Equatable, Sendable {
    /// Names of files in the downloads folder that no record referenced.
    public var removedFiles: [String] = []
    /// Ids of completed records with a file missing.
    public var removedRecords: [String] = []
}

extension DownloadStore {
    /// Space kept free beyond a book's size before storage counts as low.
    public nonisolated static let lowStorageMargin: Int64 = 1_000_000_000

    public nonisolated static let resumeFolderName = ".resume"

    // MARK: - Resume data

    /// Resume data lives in a hidden folder next to `downloads.json`, one
    /// file per part, because it can be large and changes often.
    public var resumeDirectory: URL {
        directory.appendingPathComponent(Self.resumeFolderName, isDirectory: true)
    }

    /// Record ids come from the server and from an editable file, so the
    /// file name is a hash of the id, never the id itself.
    public func resumeDataURL(recordID: String, partIndex: Int) -> URL {
        resumeDirectory.appendingPathComponent("\(Self.resumeKey(recordID))-\(partIndex).resumedata")
    }

    public nonisolated static func resumeKey(_ recordID: String) -> String {
        SHA256.hash(data: Data(recordID.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    public func saveResumeData(_ data: Data, recordID: String, partIndex: Int) {
        let fm = FileManager.default
        try? fm.createDirectory(at: resumeDirectory, withIntermediateDirectories: true)
        try? data.write(to: resumeDataURL(recordID: recordID, partIndex: partIndex), options: .atomic)
    }

    public func resumeData(recordID: String, partIndex: Int) -> Data? {
        try? Data(contentsOf: resumeDataURL(recordID: recordID, partIndex: partIndex))
    }

    public func removeResumeData(recordID: String, partIndex: Int) {
        try? FileManager.default.removeItem(at: resumeDataURL(recordID: recordID, partIndex: partIndex))
        removeResumeFolderIfEmpty()
    }

    /// Whether any file of the book left data to resume from.
    public func hasResumeData(recordID: String) -> Bool {
        let prefix = Self.resumeKey(recordID) + "-"
        return ((try? FileManager.default.contentsOfDirectory(atPath: resumeDirectory.path)) ?? []).contains { $0.hasPrefix(prefix) }
    }

    public func removeResumeData(recordID: String) {
        let prefix = Self.resumeKey(recordID) + "-"
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: resumeDirectory.path)) ?? [] where name.hasPrefix(prefix) {
            try? fm.removeItem(at: resumeDirectory.appendingPathComponent(name))
        }
        removeResumeFolderIfEmpty()
    }

    /// An empty `.resume` folder is removed so the downloads folder holds
    /// only audio and `downloads.json` when nothing is in flight.
    private func removeResumeFolderIfEmpty() {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: resumeDirectory.path), names.isEmpty else { return }
        try? fm.removeItem(at: resumeDirectory)
    }

    // MARK: - Played

    public func markPlayed(id: String, at date: Date = .now) {
        guard var record = records[id] else { return }
        if let previous = record.lastPlayedAt, abs(date.timeIntervalSince(previous)) < 60 { return }
        record.lastPlayedAt = date
        upsert(record)
    }

    // MARK: - Storage accounting

    public nonisolated static func volumeFreeSpace(at url: URL) -> Int64? {
        #if os(watchOS)
        // watchOS has no "important usage" figure; the plain one is the
        // space free right now, without what the system could purge.
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return values?.volumeAvailableCapacity.map(Int64.init)
        #else
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
        #endif
    }

    public var freeSpace: Int64? { freeSpaceProvider() }

    /// True when downloading `bytes` more would leave less than 1 GB free.
    /// False when the free space can't be determined.
    public func isLowStorage(forBytes bytes: Int64) -> Bool {
        guard let free = freeSpace else { return false }
        return free < max(bytes, 0) &+ Self.lowStorageMargin
    }

    /// Space a file or folder (recursively) takes on disk.
    public nonisolated static func allocatedSize(of url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey]
        func size(_ values: URLResourceValues?) -> Int64 {
            Int64(values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? values?.fileSize ?? 0)
        }
        let rootValues = try? url.resourceValues(forKeys: keys)
        guard rootValues?.isDirectory == true else { return size(rootValues) }
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys)) else { return 0 }
        var total: Int64 = 0
        for case let child as URL in enumerator {
            let values = try? child.resourceValues(forKeys: keys)
            if values?.isDirectory != true { total &+= size(values) }
        }
        return total
    }

    /// Space one book's files take on disk.
    public func bytesOnDisk(for record: DownloadRecord) -> Int64 {
        record.resolvedParts.reduce(0) { $0 &+ Self.allocatedSize(of: localURL(for: $1)) }
    }

    /// Measured again only when a download is added, removed, or
    /// changes state: it walks the downloads folder, and screens ask at
    /// each redraw, many times a second while a book downloads.
    public var totalBytesOnDisk: Int64 {
        let downloads = records.mapValues(\.status)
        if let measured, measured.downloads == downloads { return measured.bytes }
        let bytes = Self.allocatedSize(of: directory)
        measured = (downloads, bytes)
        return bytes
    }

    public func storageSummary() -> DownloadStorageSummary {
        let books = records.values.map { record in
            DownloadStorageItem(
                id: record.id,
                title: record.title,
                author: record.author,
                status: record.status,
                bytes: bytesOnDisk(for: record),
                lastPlayedAt: record.lastPlayedAt,
                completedAt: record.completedAt
            )
        }
        .sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.title < $1.title }
        return DownloadStorageSummary(totalBytes: totalBytesOnDisk, freeBytes: freeSpace, books: books)
    }

    /// Deletes every download: audio files, resume data and records. Files
    /// outside the downloads folder (progress, library cache) are not
    /// touched. Callers with running transfers go through
    /// `DownloadManager.removeAll()`, which cancels them first.
    public func removeAll() {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? [] where name != Self.metadataFileName {
            try? fm.removeItem(at: directory.appendingPathComponent(name))
        }
        dropRecords(Array(records.keys))
        persist()
    }

    // MARK: - Orphans

    /// Launch-time cleanup. Deletes files in the downloads folder that no
    /// record references (leaving `downloads.json`, hidden files and
    /// folders alone), resume data whose part is gone or finished, and
    /// completed records with a file missing, together with the files they
    /// still have. Run it before any download starts.
    @discardableResult
    public func sweepOrphans() -> OrphanSweepResult {
        let fm = FileManager.default
        var result = OrphanSweepResult()
        // With records that could not be read, a file no record names may
        // be one of theirs: nothing is deleted on that evidence.
        guard !couldNotReadRecords else { return result }
        completeIDs.removeAll()

        var dangling: [String] = []
        for record in records.values where record.status == .completed {
            let parts = record.resolvedParts
            if parts.contains(where: { !fm.fileExists(atPath: localURL(for: $0).path) }) {
                removeFiles(for: record)
                removeResumeData(recordID: record.id)
                dangling.append(record.id)
            }
        }
        dropRecords(dangling)
        result.removedRecords = dangling.sorted()

        let referenced = Set(records.values.flatMap { record in
            record.resolvedParts.map { localURL(for: $0).lastPathComponent }
        })
        for name in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? [] {
            if name == Self.metadataFileName || name.hasPrefix(".") || referenced.contains(name) { continue }
            let url = directory.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { continue }
            if (try? fm.removeItem(at: url)) != nil { result.removedFiles.append(name) }
        }
        result.removedFiles.sort()

        // Resume data for parts that are gone or already on disk.
        var wanted = Set<String>()
        for record in records.values where record.status != .completed {
            for part in record.resolvedParts where !part.isComplete {
                wanted.insert(resumeDataURL(recordID: record.id, partIndex: part.index).lastPathComponent)
            }
        }
        for name in (try? fm.contentsOfDirectory(atPath: resumeDirectory.path)) ?? [] where !wanted.contains(name) {
            try? fm.removeItem(at: resumeDirectory.appendingPathComponent(name))
        }
        removeResumeFolderIfEmpty()
        return result
    }
}
