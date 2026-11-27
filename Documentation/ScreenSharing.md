# Publish an iOS screen

For in-app screen sharing, enable `try await room.setScreenShareEnabled(true)` in response to a user action. ReplayKit requests consent and supplies video frames. Disable it with `try await room.setScreenShareEnabled(false)`. The remote publication uses the screen-share source. The SDK also renders screen tracks published by other clients.

## Share the whole device

1. Add a **Broadcast Upload Extension** target and the **DTelecomBroadcast** Swift package product to that target. This product contains the ReplayKit sample handler.
2. Enable the same App Group capability on the containing app and extension. Add the string key `DTelecomScreenShareAppGroup` to both Info.plists with that group identifier.
3. Set the extension's `NSExtensionPointIdentifier` to `com.apple.broadcast-services-upload`, the principal class to `$(PRODUCT_MODULE_NAME).SampleHandler`, and `RPBroadcastProcessMode` inside `NSExtensionAttributes` to `RPBroadcastProcessModeSampleBuffer`.
4. Implement the principal class in the extension.

```swift
import DTelecomBroadcast

final class SampleHandler: DTelecomBroadcastSampleHandler {}
```

After joining the room, call `setScreenShareEnabled(true)` to prepare the screen publication and its App Group socket. Present Apple's `RPSystemBroadcastPickerView` with `preferredExtension` set to your extension's bundle identifier. The user starts the broadcast through the system picker. If the user cancels before the extension starts, let them turn sharing off in your app. Disabling screen sharing closes the socket and ends the extension's stream. This publishes screen video; microphone audio uses the room's microphone publication. Device-wide sharing requires signing both targets with the same App Group entitlement.
