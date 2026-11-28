# dTelecom Rooms for iOS

Join a dTelecom Meet meeting or watch and host a dTelecom Live stream using the native Swift SDK. The example targets iOS 16 or later and uses VisionKit on devices that support QR scanning.

<img src="join-room.jpg" alt="Rooms invite screen with paste, QR scan and participant name fields" width="320">

1. Open `Rooms.xcodeproj` in Xcode. The Rooms target links the Swift package at the root of this checkout.
2. Choose a simulator or an iPhone and run the Rooms scheme. For an iPhone, select your development team and an available example bundle identifier in **Signing & Capabilities**.
3. Open the Share menu in [Meet](https://dtelecom-meet.vercel.app) or [Live](https://dtelecom-live.vercel.app). In Rooms, scan the QR code on a supported iPhone or paste the full invitation link. Enter your name and tap **Join room**.
4. In a meeting, turn on the microphone or camera to publish. In a broadcast, use the host invitation to publish or the viewer invitation to watch. Audio and video start with local capture off. Use the output picker to select an available playback route. Messages in Room chat are visible to the room's participants.

For encrypted media, enable **End-to-end encrypted media** before joining and type the same key on each participant's device. Preserve case, whitespace and padding. The key stays separate from the invite and admission request. The hosted Meet and Live web interfaces support ordinary rooms. For an encrypted session, every participant needs a client with the same media key.

The example accepts the public Meet and Live issuers defined in `Rooms/RoomInvite.swift`. Each issuer provides the token, primary WebSocket node and any ranked alternatives. Your own app can obtain those values from its own backend.
