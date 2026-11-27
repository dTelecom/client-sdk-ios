import Foundation

public enum RoomConnectionState: Equatable { case disconnected, connecting, connected, reconnecting }

public enum RoomTrackSource: Hashable {
    case camera, microphone, screenShare, screenShareAudio, unknown

    init(_ source: Livekit_TrackSource) {
        switch source {
        case .camera: self = .camera
        case .microphone: self = .microphone
        case .screenShare: self = .screenShare
        case .screenShareAudio: self = .screenShareAudio
        default: self = .unknown
        }
    }
}

public struct RoomPublication: Identifiable, Equatable {
    public let id: String
    public let name: String
    public let source: RoomTrackSource
    public let muted: Bool
    public let encrypted: Bool
    let encryptionType: Livekit_Encryption.TypeEnum
    let type: Livekit_TrackType
    public let width: Int
    public let height: Int

    init(_ info: Livekit_TrackInfo) {
        id = info.sid
        name = info.name
        source = RoomTrackSource(info.source)
        muted = info.muted
        encrypted = info.encryption != .none
        encryptionType = info.encryption
        type = info.type
        width = Int(info.width)
        height = Int(info.height)
    }
}

public enum RoomConnectionQuality: Equatable { case poor, good, excellent, unknown }

public struct RoomParticipant: Identifiable, Equatable {
    public let id: String
    public let identity: String
    public let name: String
    public let metadata: String
    public let publications: [RoomPublication]
    public let canPublish: Bool
    public let canPublishData: Bool
    public let canSubscribe: Bool
    public internal(set) var isSpeaking = false
    public internal(set) var connectionQuality = RoomConnectionQuality.unknown
    let version: UInt32
    let allowedSources: Set<RoomTrackSource>
    let joinedAt: Int64

    init(_ info: Livekit_ParticipantInfo, previous: RoomParticipant? = nil) {
        id = info.sid
        identity = info.identity
        name = info.name
        metadata = info.metadata
        publications = info.tracks.map(RoomPublication.init)
        canPublish = info.permission.canPublish
        canPublishData = info.permission.canPublishData
        canSubscribe = info.permission.canSubscribe
        allowedSources = Set(info.permission.canPublishSources.map(RoomTrackSource.init))
        joinedAt = info.joinedAt
        version = info.version
        isSpeaking = previous?.isSpeaking ?? false
        connectionQuality = previous?.connectionQuality ?? .unknown
    }
}

public struct RoomDataMessage {
    public let data: Data
    public let sender: RoomParticipant?
    public let topic: String?
    public let reliable: Bool
}

struct RoomTrackIdentity: Hashable {
    let owner: String
    let source: RoomTrackSource
    let name: String
}

struct RoomTrackPreferences {
    let unsubscribed: Bool
    let settings: Livekit_UpdateTrackSettings?
}

enum RoomReceiverAdmission: Equatable {
    case awaitingPublication
    case denied(publicationID: String, muted: Bool)
    case allowed(publicationID: String)

    static func evaluate(streamID: String, nativeID: String, kind: String, participants: [RoomParticipant]) -> Self {
        let parts = streamID.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        guard let owner = parts.first, !owner.isEmpty,
              let participant = participants.first(where: { $0.id == owner }) else { return .awaitingPublication }
        let id = parts.count == 2 && !parts[1].isEmpty ? String(parts[1]) : nativeID
        guard let publication = participant.publications.first(where: { $0.id == id }) else { return .awaitingPublication }
        let expected: Livekit_TrackType
        switch kind {
        case "audio": expected = .audio
        case "video": expected = .video
        default: return .awaitingPublication
        }
        guard publication.type == expected else { return .awaitingPublication }
        if publication.encryptionType == .gcm { return .allowed(publicationID: id) }
        return .denied(publicationID: id, muted: publication.muted)
    }
}
