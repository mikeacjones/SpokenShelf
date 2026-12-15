import Foundation

/// Response from POST /api/items/:id/play
public struct PlaybackSession: Decodable, Sendable {
    public let id: String
    public let libraryItemId: String
    public let duration: Double
    public let playMethod: Int
    public let chapters: [BookChapter]?
    public let audioTracks: [AudioTrack]
    public let currentTime: Double?
    public let startedAt: Int64?
    public let serverVersion: String?

    /// `playMethod` value for files served as-is (not transcoded).
    public static let directPlay = 0
}

public struct BookChapter: Codable, Identifiable, Hashable, Sendable {
    public let id: Int
    public let start: Double
    public let end: Double
    public let title: String

    public init(id: Int, start: Double, end: Double, title: String) {
        self.id = id
        self.start = start
        self.end = end
        self.title = title
    }

    public var duration: Double { end - start }
}

public struct AudioTrack: Codable, Hashable, Sendable {
    public let index: Int
    public let ino: String?
    public let duration: Double
    public let contentUrl: String
    public let mimeType: String?
    public let title: String?
    public let startOffset: Double?
    public let metadata: FileMetadata?

    public struct FileMetadata: Codable, Hashable, Sendable {
        public let filename: String?
        public let ext: String?
        /// File size in bytes, used to verify downloads.
        public var size: Int64? = nil
    }

    /// File extension to save a download under. AVFoundation picks the
    /// decoder for a local file from its extension, so an MP3 saved as
    /// `.m4b` won't play.
    public var fileExtension: String {
        // The extension comes from the server and ends up in a file name.
        if let ext = FileNameSanitizer.fileExtension(metadata?.ext) {
            return ext
        }
        switch mimeType?.lowercased() {
        case "audio/mpeg": return "mp3"
        case "audio/flac", "audio/x-flac": return "flac"
        case "audio/aac": return "aac"
        case "audio/ogg": return "ogg"
        case "audio/opus": return "opus"
        case "audio/wav", "audio/x-wav": return "wav"
        case "audio/x-m4a": return "m4a"
        default: return "m4b"
        }
    }
}

public struct StartSessionRequest: Encodable, Sendable {
    public let deviceInfo: DeviceInfo
    public let supportedMimeTypes: [String]
    public let mediaPlayer: String
    public let forceTranscode: Bool?
    public let forceDirectPlay: Bool?

    public struct DeviceInfo: Codable, Equatable, Sendable {
        public let deviceId: String
        public let clientName: String
        public let clientVersion: String
        public let manufacturer: String
        public let model: String

        public init(
            deviceId: String,
            clientName: String,
            clientVersion: String,
            manufacturer: String,
            model: String
        ) {
            self.deviceId = deviceId
            self.clientName = clientName
            self.clientVersion = clientVersion
            self.manufacturer = manufacturer
            self.model = model
        }
    }

    public static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
    }

    public static func ios(deviceId: String, deviceModel: String, forceTranscode: Bool = false) -> StartSessionRequest {
        StartSessionRequest(
            deviceInfo: .init(
                deviceId: deviceId,
                clientName: "SpokenShelf",
                clientVersion: appVersion,
                manufacturer: "Apple",
                model: deviceModel
            ),
            supportedMimeTypes: ["audio/mp4", "audio/mpeg", "audio/x-m4a", "audio/aac"],
            mediaPlayer: "avfoundation",
            forceTranscode: forceTranscode,
            forceDirectPlay: false
        )
    }
}

extension Array where Element == BookChapter {
    /// The chapter playing at `time`. A time at or past the last chapter's
    /// start counts as the last chapter, so the end of the book has one.
    public func chapter(at time: Double) -> BookChapter? {
        if let hit = first(where: { time >= $0.start && time < $0.end }) {
            return hit
        }
        if let last, time >= last.start {
            return last
        }
        return nil
    }
}
