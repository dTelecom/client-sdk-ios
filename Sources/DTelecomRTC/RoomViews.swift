import SwiftUI

public struct RoomCredentials: Hashable {
    public let url: URL
    public let token: String
    public let fallbackURLs: [URL]

    public init(url: URL, token: String, fallbackURLs: [URL] = []) {
        self.url = url
        self.token = token
        self.fallbackURLs = fallbackURLs
    }
}

/// Creates a room for its children and disconnects when they leave or the credentials change.
/// To share a room already owned by your app, pass it directly to a view or via environmentObject.
@MainActor public struct RoomView<Content: View>: View {
    private let credentials: RoomCredentials
    private let mediaKey: String?
    private let content: (Room) -> Content

    public init(credentials: RoomCredentials, mediaKey: String? = nil,
                @ViewBuilder content: @escaping (Room) -> Content) {
        self.credentials = credentials
        self.mediaKey = mediaKey
        self.content = content
    }

    public var body: some View {
        Session(credentials: credentials, mediaKey: mediaKey, content: content)
            .id(SessionID(credentials: credentials, key: mediaKey))
    }

    private struct SessionID: Hashable {
        let credentials: RoomCredentials
        let key: String?
    }

    private struct Session: View {
        let credentials: RoomCredentials
        let mediaKey: String?
        let content: (Room) -> Content
        @StateObject private var room = Room()

        init(credentials: RoomCredentials, mediaKey: String?, content: @escaping (Room) -> Content) {
            self.credentials = credentials
            self.mediaKey = mediaKey
            self.content = content
        }

        var body: some View {
            content(room)
                .environmentObject(room)
                .task {
                    do {
                        if let mediaKey { try room.setEncryptionKey(mediaKey) }
                        try await room.connect(url: credentials.url, token: credentials.token, fallbackURLs: credentials.fallbackURLs)
                        // Scope the room to this view's cancellable task even while it is idle.
                        while !Task.isCancelled { try await Task.sleep(nanoseconds: 60_000_000_000) }
                    } catch {
                        // connect() publishes admission/transport errors for the host content.
                    }
                    await room.disconnect()
                }
        }
    }
}


public struct RoomVideoTile: Identifiable {
    public struct ID: Hashable {
        let participant: String
        let source: RoomTrackSource
        let publication: String?
    }
    public let participant: RoomParticipant
    public let publication: RoomPublication?
    public let source: RoomTrackSource
    public var id: ID { .init(participant: participant.identity, source: source, publication: publication?.id) }
}

public extension Room {
    /// Build camera and screen-share tiles, optionally retaining a participant's place with the camera off.
    func videoTiles(includeLocal: Bool = true, cameraPlaceholders: Bool = true) -> [RoomVideoTile] {
        let members = (includeLocal ? [localParticipant].compactMap { $0 } : []) + participants
        return members.flatMap { member -> [RoomVideoTile] in
            var tiles = member.publications.filter { $0.source == .camera || $0.source == .screenShare }
                .map { RoomVideoTile(participant: member, publication: $0, source: $0.source) }
            if cameraPlaceholders && !tiles.contains(where: { $0.source == .camera }) {
                tiles.append(RoomVideoTile(participant: member, publication: nil, source: .camera))
            }
            return tiles
        }
    }
}

/// Apply speaking/share priority between pages and keep existing positions within each page.
public struct RoomTileOrder {
    private var previous: [RoomVideoTile.ID] = []
    private var pageSize = 0
    public init() {}

    public mutating func update(_ tiles: [RoomVideoTile], pageSize: Int,
                                sortBy comparator: ((RoomVideoTile, RoomVideoTile) -> Bool)? = nil) -> [RoomVideoTile] {
        let ranked = tiles.sorted(by: comparator ?? { lhs, rhs in
            if lhs.source != rhs.source { return lhs.source == .screenShare }
            if lhs.participant.isSpeaking != rhs.participant.isSpeaking { return lhs.participant.isSpeaking }
            if (lhs.publication == nil) != (rhs.publication == nil) { return lhs.publication != nil }
            return (lhs.participant.joinedAt, lhs.participant.id) < (rhs.participant.joinedAt, rhs.participant.id)
        })
        var result = ranked
        if pageSize > 0 && pageSize == self.pageSize {
            for offset in stride(from: 0, to: ranked.count, by: pageSize) {
                let end = min(offset + pageSize, ranked.count)
                let page = ranked[offset..<end]
                let retained = Set(previous.dropFirst(offset).prefix(end - offset)).intersection(page.map(\.id))
                var incoming = page.filter { !retained.contains($0.id) }.makeIterator()
                for slot in offset..<end {
                    if slot < previous.count, let old = page.first(where: { $0.id == previous[slot] }) { result[slot] = old }
                    else if let next = incoming.next() { result[slot] = next }
                }
            }
        }
        previous = result.map(\.id)
        self.pageSize = pageSize
        return result
    }
}

/// Renders a publication and reports its displayed pixel dimensions to the room.
@MainActor public struct RoomVideoTrackView: View {
    @ObservedObject private var room: Room
    private let publicationID: String
    private let mirror: Bool
    private let fill: Bool

    public init(room: Room, publicationID: String, mirror: Bool = false, fill: Bool = true) {
        self.room = room
        self.publicationID = publicationID
        self.mirror = mirror
        self.fill = fill
    }

    public var body: some View {
        GeometryReader { _ in
            RTCVideoView(track: room.videoTrack(for: publicationID), mirror: mirror, fill: fill)
                .background {
                    if room.participants.contains(where: { $0.publications.contains(where: { $0.id == publicationID }) }) {
                        RoomVideoViewport(room: room, publicationID: publicationID)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
        }
        .id(publicationID)
    }
}
