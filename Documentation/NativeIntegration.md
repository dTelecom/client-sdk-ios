# Native calls and microphone processing

## CallKit

Use `SystemCalls` on the main actor to integrate your own call invitations. Allocate one stable UUID per call. Supply your own PushKit registration, app capabilities and backend callbacks. In the incoming VoIP push handler report the validated invitation promptly via `SystemCalls.reportIncoming`, then finish the PushKit callback. CallKit owns the system UI and audio activation. The host owns admission to the room, media permissions and any media key.

Install an observer of `systemCallActionNotification` and also drain `SystemCalls.pendingActions` at launch. Actions contain an event ID, call UUID and action name; mute events also carry the desired state. Process the oldest action, reconcile its call ID with your own invitation state, then call `SystemCalls.acknowledge` with its event ID. Make application-side work idempotent so it can be retried after interruption. Listen for answer or outgoing to join, mute to update the microphone, and end, remoteEnd or reset to leave. Audio activation and deactivation events describe system audio ownership.

Use the outgoing, connected, answer, setMuted and end methods to coordinate your in-app controls with CallKit. A remote cancellation calls `SystemCalls.reportRemoteEnd`. One system call can be active at a time. The foreground Rooms example works with ordinary invitations and requires no push integration.

## Microphone processing

`MicrophoneProcessing.shared` owns a synchronous capture processor slot on the SDK's audio processing module. Supply an object conforming to `LKRTCAudioCustomProcessingDelegate` with `setProcessor`. WebRTC provides the sample rate and channel count at initialization and gives the processor temporary access to each capture buffer before encoding and media encryption. Keep processing bounded on the audio thread. Set the processor to nil on leave and release the app's resources after detaching it.

For example, this processor silences captured frames while attached. It uses the WebRTC buffer in place and never retains the buffer pointer. Use the ordinary microphone toggle for user mute controls.

```swift
import DTelecomRTC
import Foundation
import LiveKitWebRTC

final class SilenceProcessor: NSObject, LKRTCAudioCustomProcessingDelegate {
    func audioProcessingInitialize(sampleRate: Int, channels: Int) {}
    func audioProcessingProcess(audioBuffer: LKRTCAudioBuffer) {
        for channel in 0..<audioBuffer.channels {
            audioBuffer.rawBuffer(forChannel: channel).update(repeating: 0, count: audioBuffer.frames)
        }
    }
    func audioProcessingRelease() {}
}

let processor = SilenceProcessor()
MicrophoneProcessing.shared.setProcessor(processor)
// At the end of the effect:
MicrophoneProcessing.shared.setProcessor(nil)
```
