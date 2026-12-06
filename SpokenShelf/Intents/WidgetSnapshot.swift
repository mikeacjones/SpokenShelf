import Foundation

/// What the widget shows: the current book and its progress. The app
/// writes it to the shared app group container; the widget only reads.
/// Nothing else (no Keychain item, no download) lives in the group.
struct WidgetSnapshot: Codable, Equatable, Sendable {
    var itemID: String?
    var title: String
    var author: String
    var progress: Double
    var timeLeft: Double
    var isPlaying: Bool
    var updatedAt: Date

    static let appGroup = "group.tv.cruzjones.spokenshelf"
    static let widgetKind = "tv.cruzjones.spokenshelf.nowplaying"

    static var empty: WidgetSnapshot {
        WidgetSnapshot(itemID: nil, title: "", author: "", progress: 0, timeLeft: 0, isPlaying: false, updatedAt: .distantPast)
    }

    static var containerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
    }

    static var fileURL: URL? { containerURL?.appendingPathComponent("widget-snapshot.json") }
    static var coverURL: URL? { containerURL?.appendingPathComponent("widget-cover.jpg") }

    static func load() -> WidgetSnapshot {
        guard let url = fileURL, let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(WidgetSnapshot.self, from: data) else { return .empty }
        return snapshot
    }

    func save() {
        guard let url = Self.fileURL, let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
