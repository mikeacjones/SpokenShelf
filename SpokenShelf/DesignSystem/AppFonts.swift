import CoreText
import Foundation
import Observation
import SwiftUI

/// The custom font family in use, for `Font`'s text styles below to read.
/// It is observable, so a view whose body asks for `.subheadline` is
/// redrawn when the family changes or finishes downloading, without that
/// view knowing about fonts.
///
/// `SettingsStore` writes it, on the main actor only; it is a plain class
/// because `Font`'s static members are not actor-isolated.
@Observable
final class AppFontState: @unchecked Sendable {
    static let shared = AppFontState()
    /// The PostScript name of an installed family's regular face, or nil for
    /// the system font. `Font.custom` finds a font by this name, not by its
    /// family name; weights then come from the same family.
    var face: String?
}

/// Unpacks an LZMA-compressed `.fontpack` archive built by `scripts/pack_fonts.swift`.
enum FontPack {
    enum Error: Swift.Error {
        case invalidMagic
        case unsupportedVersion
        case truncated
        case invalidFilename
        case missingExpectedFile(String)
    }

    private static let magic = Data("SSFP".utf8)
    private static let formatVersion: UInt8 = 1

    static func unpack(_ compressed: Data) throws -> [(name: String, data: Data)] {
        let raw = try (compressed as NSData).decompressed(using: .lzma) as Data
        guard raw.count >= 6 else { throw Error.truncated }
        guard raw.prefix(4) == magic else { throw Error.invalidMagic }
        guard raw[4] == formatVersion else { throw Error.unsupportedVersion }

        let count = Int(raw[5])
        var cursor = 6
        var entries: [(name: String, data: Data)] = []
        entries.reserveCapacity(count)

        for _ in 0..<count {
            guard cursor + 2 <= raw.count else { throw Error.truncated }
            let nameLen = Int(UInt16(raw[cursor]) << 8 | UInt16(raw[cursor + 1]))
            cursor += 2
            guard nameLen > 0, cursor + nameLen <= raw.count else { throw Error.truncated }
            guard let name = String(data: raw[cursor..<(cursor + nameLen)], encoding: .utf8),
                  !name.contains("/"), !name.contains(".."), name.hasSuffix(".ttf")
            else {
                throw Error.invalidFilename
            }
            cursor += nameLen

            guard cursor + 4 <= raw.count else { throw Error.truncated }
            let ttfLen = Int(
                (UInt32(raw[cursor]) << 24)
                | (UInt32(raw[cursor + 1]) << 16)
                | (UInt32(raw[cursor + 2]) << 8)
                | UInt32(raw[cursor + 3])
            )
            cursor += 4
            guard cursor + ttfLen <= raw.count else { throw Error.truncated }
            entries.append((name, Data(raw[cursor..<(cursor + ttfLen)])))
            cursor += ttfLen
        }
        return entries
    }

    static func unpack(_ compressed: Data, to directory: URL, expectedFiles: [String]) throws {
        let entries = try unpack(compressed)
        let byName = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0.data) })
        for expected in expectedFiles where byName[expected] == nil {
            throw Error.missingExpectedFile(expected)
        }

        let fm = FileManager.default
        let parent = directory.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        excludeFromBackup(parent)

        let staging = parent.appendingPathComponent(".unpack-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        for expected in expectedFiles {
            guard let fontData = byName[expected] else { continue }
            let dest = staging.appendingPathComponent(expected)
            try fontData.write(to: dest, options: .atomic)
            excludeFromBackup(dest)
        }
        excludeFromBackup(staging)

        if fm.fileExists(atPath: directory.path) {
            try fm.removeItem(at: directory)
        }
        try fm.moveItem(at: staging, to: directory)
        excludeFromBackup(directory)
    }

    private static func excludeFromBackup(_ url: URL) {
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutable.setResourceValues(values)
    }
}

/// Fetches optional font families on demand via Apple On-Demand Resources,
/// unpacks their `.fontpack` files into `Application Support/Fonts/<choice>/`
/// (excluded from backups and immune to iOS ODR cache eviction), and registers
/// them for this process with CoreText.
@Observable
@MainActor
final class OnDemandFonts {
    enum Status: Equatable, Sendable {
        case notDownloaded
        case downloading
        case installed
        case failed
    }

    static let shared = OnDemandFonts()

    let baseDirectory: URL
    private let bundle: Bundle

    private(set) var statuses: [FontChoice: Status] = [:]
    @ObservationIgnored private var registered: Set<FontChoice> = []
    @ObservationIgnored private var inFlight: [FontChoice: Task<Bool, Never>] = [:]

    init(baseDirectory: URL? = nil, bundle: Bundle = .main) {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.baseDirectory = baseDirectory ?? appSupport.appendingPathComponent("Fonts", isDirectory: true)
        self.bundle = bundle
        refreshStatuses()
    }

    func familyDirectory(for choice: FontChoice) -> URL {
        baseDirectory.appendingPathComponent(choice.rawValue, isDirectory: true)
    }

    func isCachedOnDisk(_ choice: FontChoice) -> Bool {
        guard choice.isDownloadable else { return true }
        let dir = familyDirectory(for: choice)
        let fm = FileManager.default
        return choice.fontFileNames.allSatisfy { fm.fileExists(atPath: dir.appendingPathComponent($0).path) }
    }

    func isRegistered(_ choice: FontChoice) -> Bool {
        !choice.isDownloadable || registered.contains(choice)
    }

    func status(for choice: FontChoice) -> Status {
        guard choice.isDownloadable else { return .installed }
        return statuses[choice] ?? (isCachedOnDisk(choice) ? .installed : .notDownloaded)
    }

    func refreshStatuses() {
        for choice in FontChoice.allCases where choice.isDownloadable {
            if statuses[choice] == .downloading { continue }
            statuses[choice] = isCachedOnDisk(choice) ? .installed : .notDownloaded
        }
    }

    /// Synchronously registers an already-cached family (<3 ms for 4 TTFs) so
    /// cold launch avoids any system-font flash before the first SwiftUI frame.
    @discardableResult
    func registerIfCached(_ choice: FontChoice) -> Bool {
        guard choice.isDownloadable else { return true }
        guard isCachedOnDisk(choice) else {
            if statuses[choice] != .downloading {
                statuses[choice] = .notDownloaded
            }
            return false
        }
        if registered.contains(choice) {
            statuses[choice] = .installed
            return true
        }
        let dir = familyDirectory(for: choice)
        for fileName in choice.fontFileNames {
            let url = dir.appendingPathComponent(fileName)
            var cfError: Unmanaged<CFError>?
            let ok = CTFontManagerRegisterFontsForURL(url as CFURL, .process, &cfError)
            if !ok {
                let alreadyRegistered: Bool
                if let err = cfError?.takeRetainedValue() {
                    alreadyRegistered = (CFErrorGetDomain(err) as String) == (kCTFontManagerErrorDomain as String)
                        && CFErrorGetCode(err) == CTFontManagerError.alreadyRegistered.rawValue
                } else {
                    alreadyRegistered = false
                }
                if !alreadyRegistered {
                    return false
                }
            }
        }
        registered.insert(choice)
        statuses[choice] = .installed
        return true
    }

    /// Registers every family already unpacked on disk so Appearance tiles
    /// render previously downloaded typefaces immediately.
    func registerCachedFamilies() {
        for choice in FontChoice.allCases where choice.isDownloadable {
            _ = registerIfCached(choice)
        }
    }

    /// Fetches the family's ODR pack if needed, unpacks it into Application
    /// Support, releases the ODR request, and registers all weights.
    @discardableResult
    func request(_ choice: FontChoice) async -> Bool {
        guard choice.isDownloadable else { return true }
        if registerIfCached(choice) { return true }
        if let existing = inFlight[choice] {
            return await existing.value
        }

        statuses[choice] = .downloading
        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self,
                  let tag = choice.odrTag,
                  let packName = choice.packResourceName
            else { return false }

            let expectedFiles = choice.fontFileNames
            let destDir = self.familyDirectory(for: choice)
            let request = NSBundleResourceRequest(tags: [tag], bundle: self.bundle)
            request.loadingPriority = NSBundleResourceRequestLoadingPriorityUrgent

            do {
                try await request.beginAccessingResources()
                let packData: Data
                do {
                    defer { request.endAccessingResources() }
                    guard let packURL = request.bundle.url(forResource: packName, withExtension: "fontpack") else {
                        throw FontPack.Error.missingExpectedFile("\(packName).fontpack")
                    }
                    packData = try await Task.detached(priority: .userInitiated) {
                        try Data(contentsOf: packURL)
                    }.value
                }
                try await Task.detached(priority: .userInitiated) {
                    try FontPack.unpack(packData, to: destDir, expectedFiles: expectedFiles)
                }.value
                let ok = self.registerIfCached(choice)
                if !ok { self.statuses[choice] = .failed }
                return ok
            } catch {
                self.statuses[choice] = .failed
                return false
            }
        }
        inFlight[choice] = task
        let result = await task.value
        inFlight[choice] = nil
        return result
    }

    #if DEBUG
    @discardableResult
    func installAllForTesting() async -> Bool {
        var allOK = true
        for choice in FontChoice.allCases where choice.isDownloadable {
            if !(await request(choice)) { allOK = false }
        }
        return allOK
    }

    func removeCachedForTesting(_ choice: FontChoice) {
        guard choice.isDownloadable else { return }
        let dir = familyDirectory(for: choice)
        for fileName in choice.fontFileNames {
            let url = dir.appendingPathComponent(fileName)
            CTFontManagerUnregisterFontsForURL(url as CFURL, .process, nil)
        }
        try? FileManager.default.removeItem(at: dir)
        registered.remove(choice)
        statuses[choice] = .notDownloaded
    }
    #endif
}

/// The system text styles, redeclared so the whole app follows an installed
/// custom font: `.font(.subheadline)` anywhere in this module resolves here,
/// not to SwiftUI's member. With no custom family each returns exactly what
/// SwiftUI's would; with one, the family at the style's default size,
/// scaling with Dynamic Type like the style it stands in for.
///
/// Navigation titles and the tab bar are drawn by UIKit and stay in the
/// system font.
extension Font {
    static func appStyle(_ style: Font.TextStyle, size: CGFloat, weight: Font.Weight? = nil) -> Font {
        guard let face = AppFontState.shared.face else { return .system(style) }
        let font = Font.custom(face, size: size, relativeTo: style)
        return weight.map { font.weight($0) } ?? font
    }

    // Sizes are the styles' sizes at the default text size.
    static var largeTitle: Font { appStyle(.largeTitle, size: 34) }
    static var title: Font { appStyle(.title, size: 28) }
    static var title2: Font { appStyle(.title2, size: 22) }
    static var title3: Font { appStyle(.title3, size: 20) }
    static var headline: Font { appStyle(.headline, size: 17, weight: .semibold) }
    static var body: Font { appStyle(.body, size: 17) }
    static var callout: Font { appStyle(.callout, size: 16) }
    static var subheadline: Font { appStyle(.subheadline, size: 15) }
    static var footnote: Font { appStyle(.footnote, size: 13) }
    static var caption: Font { appStyle(.caption, size: 12) }
    static var caption2: Font { appStyle(.caption2, size: 11) }
}
