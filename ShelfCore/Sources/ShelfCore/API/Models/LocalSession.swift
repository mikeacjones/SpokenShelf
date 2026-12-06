import Foundation

/// A stretch of listening recorded without a live server session, in the
/// shape `POST /api/session/local-all` accepts.
public struct LocalSessionPayload: Codable, Equatable, Sendable {
    public let id: String
    public let libraryId: String?
    public let libraryItemId: String
    public let episodeId: String?
    public let mediaType: String
    public let displayTitle: String
    public let displayAuthor: String
    public let duration: Double
    public let playMethod: Int
    public let mediaPlayer: String
    public let deviceInfo: DeviceInfoPayload
    public let timeListening: Double
    public let startTime: Double
    public let currentTime: Double
    public let startedAt: Int64
    public let updatedAt: Int64
    public let date: String
    public let dayOfWeek: String

    public init(
        id: String,
        libraryId: String?,
        libraryItemId: String,
        episodeId: String?,
        mediaType: String,
        displayTitle: String,
        displayAuthor: String,
        duration: Double,
        playMethod: Int,
        mediaPlayer: String,
        deviceInfo: DeviceInfoPayload,
        timeListening: Double,
        startTime: Double,
        currentTime: Double,
        startedAt: Int64,
        updatedAt: Int64,
        date: String,
        dayOfWeek: String
    ) {
        self.id = id
        self.libraryId = libraryId
        self.libraryItemId = libraryItemId
        self.episodeId = episodeId
        self.mediaType = mediaType
        self.displayTitle = displayTitle
        self.displayAuthor = displayAuthor
        self.duration = duration
        self.playMethod = playMethod
        self.mediaPlayer = mediaPlayer
        self.deviceInfo = deviceInfo
        self.timeListening = timeListening
        self.startTime = startTime
        self.currentTime = currentTime
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.date = date
        self.dayOfWeek = dayOfWeek
    }

    public struct DeviceInfoPayload: Codable, Equatable, Sendable {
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

    /// The server's "local" play method.
    public static let localPlayMethod = 3
}

public struct LocalSessionsRequest: Encodable, Sendable {
    public let sessions: [LocalSessionPayload]
}

public struct LocalSessionsResponse: Decodable, Sendable {
    public struct Result: Decodable, Sendable {
        public let id: String
        public let success: Bool
    }
    public let results: [Result]
}

/// A listening session as the server holds it: what is needed to tell
/// whether listening it was sent has arrived.
public struct ServerSession: Decodable, Sendable {
    public let id: String
    public let timeListening: Double?
    /// When the session began, in milliseconds, by the server's clock.
    public let startedAt: Int64?
}

struct ServerSessionsResponse: Decodable {
    let sessions: [ServerSession]
}
