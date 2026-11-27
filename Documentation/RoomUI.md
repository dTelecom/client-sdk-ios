# SwiftUI rooms

Use `RoomView` when a screen owns the connection. It creates an observable room for its children, joins with the supplied credentials and disconnects when that screen disappears. Replacing the credentials starts a new session. An optional `mediaKey` enables encrypted media before joining.

```swift
import DTelecomRTC
import SwiftUI

struct MeetingScreen: View {
    let credentials: RoomCredentials

    var body: some View {
        RoomView(credentials: credentials) { room in
            MeetingTiles(room: room)
        }
    }
}

struct MeetingTiles: View {
    @ObservedObject var room: Room

    var body: some View {
        ScrollView {
            LazyVStack {
                ForEach(room.videoTiles()) { tile in
                    if let publication = tile.publication, !publication.muted {
                        RoomVideoTrackView(room: room, publicationID: publication.id,
                                           fill: tile.source == .camera)
                            .frame(height: 180)
                    } else {
                        Text(tile.participant.name.isEmpty ? tile.participant.identity : tile.participant.name)
                    }
                }
            }
        }
    }
}
```

For an app-owned connection, retain your own `Room`, call `connect` once and pass that instance to `MeetingTiles`. The tile view observes its publications without taking ownership of the session.

`videoTiles()` includes available screen shares and camera placeholders. Pass `includeLocal: false` for remote participants only. Keep a `RoomTileOrder` with the screen if you paginate. Call its mutating `update(_:pageSize:sortBy:)` when the participant or track list changes to retain positions within each page.

`RoomVideoTrackView` reports displayed dimensions and visibility for adaptive subscriptions. A partially visible tile requests its full pixel size. When all tiles for the same remote publication are offscreen or their scenes are inactive, the room pauses that video. Showing a tile again resumes it. When two tiles show the same publication, the room requests the larger visible tile’s dimensions. To supply your own renderer, look up the native track using `videoTrack(for:)` and call `setTrackSettings(for:visible:width:height:)` with the actual visible pixel size.

Observe `room.dataMessages` to receive the topic, sender and bytes from reliable or lossy room data. A SwiftUI screen can subscribe using `.onReceive(room.dataMessages)`. The native Rooms app uses the web examples’ reliable chat topic and message format.
