import Foundation
import Observation

@Observable
@MainActor
public final class DownloadStore {
    public private(set) var records: [String: DownloadRecord] = [:]
    /// The downloads folder: audio files, `downloads.json`, and the
    /// `.resume` folder of partial-transfer resume data.
    public let directory: URL
    public let metadataURL: URL
    /// Free space on the device in bytes, nil when unknown. Injected by
    /// tests; the default asks the volume holding the downloads folder.
    @ObservationIgnored public let freeSpaceProvider: @MainActor () -> Int64?
    @ObservationIgnored var measured: (downloads: [String: DownloadRecord.Status], bytes: Int64)?
    /// Disk writer for `downloads.json`. Internal so tests can observe write
    /// counts without exposing test-only state on the public interface.
    @ObservationIgnored var writeMetadata: @MainActor (Data, URL) throws -> Void = { data, url in
        try data.write(to: url, options: .atomic)
    }
    @ObservationIgnored private var batchDepth = 0
    @ObservationIgnored private var needsPersist = false
    @ObservationIgnored var completeIDs = Set<String>()

    public static let metadataFileName = "downloads.json"

    public init(
        directory: URL = DownloadStore.defaultDirectory(),
        freeSpaceProvider: (@MainActor () -> Int64?)? = nil
    ) {
        self.directory = directory
        self.metadataURL = directory.appendingPathComponent(Self.metadataFileName)
        self.freeSpaceProvider = freeSpaceProvider ?? { DownloadStore.volumeFreeSpace(at: directory) }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        Self.excludeFromBackup(directory)
        load()
    }

    /// Downloads can be re-fetched from the server, so keep gigabytes of
    /// audio out of iCloud and Finder backups. The flag on a directory
    /// covers everything inside it.
    public nonisolated static func excludeFromBackup(_ directory: URL) {
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    /// Downloads live under `Documents/Downloads` so they show up in the
    /// iOS Files app under "On My iPhone -> SpokenShelf". This matches the
    /// `UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace` Info.plist
    /// flags that actually make the folder user-visible.
    public nonisolated static func defaultDirectory() -> URL {
        let fm = FileManager.default
        let docs = (try? fm.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? fm.temporaryDirectory
        return docs.appendingPathComponent("Downloads", isDirectory: true)
    }

    public var completed: [DownloadRecord] {
        records.values.filter { $0.status == .completed }.sorted { $0.startedAt > $1.startedAt }
    }

    public var active: [DownloadRecord] {
        records.values
            .filter(\.isActive)
            .sorted { $0.startedAt < $1.startedAt }
    }

    public func record(for id: String) -> DownloadRecord? {
        records[id]
    }

    public func cachedItem(for id: String) -> LibraryItem? {
        records[id]?.cachedItem
    }

    public func chapters(for id: String) -> [BookChapter] {
        records[id]?.chapters ?? []
    }

    public func isComplete(_ id: String) -> Bool {
        guard let rec = records[id], rec.status == .completed else { return false }
        if completeIDs.contains(id) { return true }
        return localTracks(for: id) != nil
    }

    public func localURL(for part: DownloadPart) -> URL {
        directory.appendingPathComponent(FileNameSanitizer.storedName(part.fileName))
    }

    /// The book's downloaded files in playback order, or nil unless the
    /// download finished and every file is still on disk.
    public func localTracks(for id: String) -> [LocalTrack]? {
        guard let rec = records[id], rec.status == .completed else {
            completeIDs.remove(id)
            return nil
        }
        let tracks = rec.resolvedParts.map {
            LocalTrack(url: localURL(for: $0), startOffset: $0.startOffset, duration: $0.duration)
        }
        let fm = FileManager.default
        guard !tracks.isEmpty, tracks.allSatisfy({ fm.fileExists(atPath: $0.url.path) }) else {
            completeIDs.remove(id)
            return nil
        }
        completeIDs.insert(id)
        return tracks
    }

    public func localURL(for record: DownloadRecord) -> URL {
        directory.appendingPathComponent(FileNameSanitizer.storedName(record.fileName))
    }

    /// `persist: false` is for byte-count updates during a download, which
    /// arrive many times a second and aren't worth a disk write each.
    @discardableResult
    public func upsert(_ record: DownloadRecord, persist shouldPersist: Bool = true) -> DownloadRecord {
        completeIDs.remove(record.id)
        if records[record.id] != record {
            records[record.id] = record
        }
        if shouldPersist { persist() }
        return record
    }

    public func cacheMetadata(for items: [LibraryItem]) {
        var changed = false
        for item in items where records[item.id] != nil {
            records[item.id]?.cachedItem = item
            changed = true
        }
        if changed { persist() }
    }

    /// Removes the record, its audio files and any resume data together.
    public func remove(id: String) {
        remove(ids: [id])
    }

    /// Removes several books, saving the records once.
    public func remove(ids: Set<String>) {
        // Records first: an interrupted delete leaves only files no record names, which sweepOrphans deletes.
        let gone = ids.compactMap { records.removeValue(forKey: $0) }
        for id in ids { completeIDs.remove(id) }
        persist()
        for record in gone { removeFiles(for: record) }
        for id in ids { removeResumeData(recordID: id) }
    }

    /// Forgets records without touching any file, for maintenance code that
    /// has already removed or kept the files deliberately.
    public func dropRecords(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        for id in ids {
            records.removeValue(forKey: id)
            completeIDs.remove(id)
        }
        persist()
    }

    public func removeFiles(for record: DownloadRecord) {
        for part in record.resolvedParts {
            try? FileManager.default.removeItem(at: localURL(for: part))
        }
    }

    /// Defers `persist()` until the outermost batch finishes, collapsing
    /// multiple record updates into a single write to `downloads.json`.
    public func batch<T>(_ updates: () throws -> T) rethrows -> T {
        batchDepth += 1
        defer {
            batchDepth -= 1
            if batchDepth == 0, needsPersist {
                needsPersist = false
                persist()
            }
        }
        return try updates()
    }

    public func persist() {
        if batchDepth > 0 {
            needsPersist = true
            return
        }
        do {
            let data = try JSONEncoder().encode(Array(records.values))
            try writeMetadata(data, metadataURL)
        } catch {
            #if DEBUG
            print("[DownloadStore] persist failed: \(error)")
            #endif
        }
    }

    /// Earlier builds saved the download URL with `?token=` in this
    /// user-visible, backed-up file. Strip it from existing records.
    private func scrubTokensFromRemoteURLs() {
        var changed = false
        for (id, record) in records {
            let scrubbed = Self.removingToken(from: record.remoteURL)
            if scrubbed != record.remoteURL {
                records[id]?.remoteURL = scrubbed
                changed = true
            }
        }
        if changed { persist() }
    }

    public nonisolated static func removingToken(from urlString: String) -> String {
        guard var comps = URLComponents(string: urlString),
              let items = comps.queryItems,
              items.contains(where: { $0.name == "token" })
        else { return urlString }
        let kept = items.filter { $0.name != "token" }
        comps.queryItems = kept.isEmpty ? nil : kept
        return comps.string ?? urlString
    }

    private func load() {
        guard let data = try? Data(contentsOf: metadataURL) else { return }
        // Record by record: one that cannot be read must not cost every
        // other download its record, and with it (at the next sweep for
        // files no record names) its audio.
        guard let list = try? JSONDecoder().decode([Lenient<DownloadRecord>].self, from: data) else {
            // Not a list at all. Nothing is known about the files here,
            // so nothing may be swept away as an orphan.
            couldNotReadRecords = true
            return
        }
        couldNotReadRecords = list.contains { $0.value == nil }
        records = Dictionary(list.compactMap(\.value).map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        scrubTokensFromRemoteURLs()
    }

    /// True when the saved records could not all be read. Files on disk
    /// may then belong to a record that was lost, and are left alone.
    public private(set) var couldNotReadRecords = false
}
