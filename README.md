# dTelecom RTC for iOS

Use the native Swift SDK to join dTelecom rooms, publish microphone, camera and screen tracks, subscribe to remote participants, and exchange room data. The [Rooms app](Examples/Rooms/README.md) opens existing dTelecom Meet and Live invitations, including signed host links.

[![Swift SDK and Rooms](https://github.com/dTelecom/client-sdk-ios/actions/workflows/test.yml/badge.svg?branch=main)](https://github.com/dTelecom/client-sdk-ios/actions/workflows/test.yml)

## Add the package

In Xcode, choose **File → Add Package Dependencies**, enter `https://github.com/dTelecom/client-sdk-ios.git`, and select **DTelecomRTC** for your app target. To build from a checkout, open `Examples/Rooms/Rooms.xcodeproj`. It links the package at the repository root. Use a Swift 6.2 or newer toolchain to resolve the pinned SwiftProtobuf dependency. The SDK deployment target is iOS 15. The SwiftUI example requires iOS 16 or later.

## Join a room

Your backend supplies a participant grant with a token, a primary WebSocket URL and optional ranked fallback URLs. Treat the token as a credential. Keep Cloud API credentials on your backend. The SDK uses signaling and ICE settings supplied by the dTelecom network.

```swift
import Foundation
import DTelecomRTC

@MainActor
func join(primary: URL, token: String, alternatives: [URL] = []) async throws -> Room {
    let room = Room()
    try await room.connect(url: primary, token: token, fallbackURLs: alternatives)
    return room
}
```

Keep the room alive for the call. Observe its participant and publication state to update your UI. Capture starts off. After the user enables their mic or camera and their grant permits it, call `try await room.setMicrophoneEnabled(true)` or `try await room.setCameraEnabled(true)`. Add microphone and camera usage descriptions to your app. Use the system route picker for headset and playback selection. Disconnect when the call ends.

Room data includes the topic, payload and sender. The web examples use reliable broadcast messages on `lk-chat-topic`. [Rooms chat implementation](Examples/Rooms)

## Encrypted audio and video

Set the same nonempty room key on each participating client. Pass the string exactly as supplied, including whitespace and base64 padding. Set it before publishing any media you want to protect. The host application manages key delivery. Each participant still needs its own room grant.

```swift
let room = Room()
try room.setEncryptionKey(mediaKey)
try await room.connect(url: primary, token: token, fallbackURLs: alternatives)
```

Observe encryption errors in your UI. The Rooms app accepts a key locally before joining. Browser participants in an encrypted session need the compatible dTelecom JS room client and its packaged encryption worker.

[SwiftUI rooms](Documentation/RoomUI.md) · [Screen sharing](Documentation/ScreenSharing.md) · [CallKit and microphone processing](Documentation/NativeIntegration.md) · [License](LICENSE) · [Attribution](NOTICE)

[Dependency checks and SwiftPM releases](Documentation/Release.md)
