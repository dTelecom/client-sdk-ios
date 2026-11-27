import AVFoundation
import AVKit
import LiveKitWebRTC
import SwiftUI

// Native audio-session ownership follows the dTelecom M150 bridge ADM observer.
final class MediaAudioSession: NSObject, LKRTCAudioDeviceModuleDelegate {
    static let shared = MediaAudioSession()
    // These flags are only accessed while holding the audio-session configuration lock.
    private var holdsActivation = false
    private var recordingActivationPending = false

    private func configure(playout: Bool, recording: Bool) -> Int {
        let session = LKRTCAudioSession.sharedInstance()
        session.lockForConfiguration()
        defer { session.unlockForConfiguration() }
        do {
            if !playout && !recording || session.useManualAudio {
                recordingActivationPending = false
                if holdsActivation {
                    try session.setActive(false)
                    holdsActivation = false
                }
                return 0
            }
            let config = LKRTCAudioSessionConfiguration.webRTC()
            let previousCategory = session.category
            config.category = recording ? AVAudioSession.Category.playAndRecord.rawValue : AVAudioSession.Category.playback.rawValue
            config.mode = recording ? AVAudioSession.Mode.videoChat.rawValue : AVAudioSession.Mode.default.rawValue
            config.categoryOptions = recording ? [.allowBluetooth, .allowBluetoothA2DP, .allowAirPlay, .defaultToSpeaker] : []
            let refresh = recording && playout && holdsActivation && session.isActive && session.activationCount == 1 &&
                (previousCategory == AVAudioSession.Category.playback.rawValue || recordingActivationPending)
            if refresh { recordingActivationPending = true }
            try session.setConfiguration(config)
            if refresh {
                try session.session.setActive(true)
                recordingActivationPending = false
            } else if !session.isActive {
                try session.setActive(true)
                if holdsActivation {
                    try session.setActive(false)
                    if !session.isActive { try session.setActive(true) }
                }
                holdsActivation = true
            }
            return 0
        } catch {
            return -4100
        }
    }

    func audioDeviceModule(_ module: LKRTCAudioDeviceModule, willEnableEngine engine: AVAudioEngine,
                           isPlayoutEnabled: Bool, isRecordingEnabled: Bool, isVoiceProcessingEnabled: Bool) -> Int {
        configure(playout: isPlayoutEnabled, recording: isRecordingEnabled)
    }

    func audioDeviceModule(_ module: LKRTCAudioDeviceModule, didDisableEngine engine: AVAudioEngine,
                           isPlayoutEnabled: Bool, isRecordingEnabled: Bool) -> Int {
        configure(playout: isPlayoutEnabled, recording: isRecordingEnabled)
    }

    func audioDeviceModule(_ module: LKRTCAudioDeviceModule, didCreateEngine engine: AVAudioEngine) -> Int { 0 }
    func audioDeviceModule(_ module: LKRTCAudioDeviceModule, willReleaseEngine engine: AVAudioEngine) -> Int { 0 }
    func audioDeviceModule(_ module: LKRTCAudioDeviceModule, willStartEngine engine: AVAudioEngine,
                           isPlayoutEnabled: Bool, isRecordingEnabled: Bool) -> Int { 0 }
    func audioDeviceModule(_ module: LKRTCAudioDeviceModule, didStopEngine engine: AVAudioEngine,
                           isPlayoutEnabled: Bool, isRecordingEnabled: Bool) -> Int { 0 }
    func audioDeviceModule(_ module: LKRTCAudioDeviceModule, engine: AVAudioEngine,
                           configureInputFromSource source: AVAudioNode?, toDestination destination: AVAudioNode,
                           format: AVAudioFormat, context: [AnyHashable: Any]) -> Int { 0 }
    func audioDeviceModule(_ module: LKRTCAudioDeviceModule, engine: AVAudioEngine,
                           configureOutputFromSource source: AVAudioNode, toDestination destination: AVAudioNode?,
                           format: AVAudioFormat, context: [AnyHashable: Any]) -> Int { 0 }
    func audioDeviceModuleDidUpdateDevices(_ module: LKRTCAudioDeviceModule) {}
    func audioDeviceModule(_ module: LKRTCAudioDeviceModule, didReceiveSpeechActivityEvent event: LKRTCSpeechActivityEvent) {}
}

public enum RTCAudioRoute {
    public static var currentOutputs: [AVAudioSessionPortDescription] { AVAudioSession.sharedInstance().currentRoute.outputs }

    /// Returns false for receive-only playback, where the system route picker owns output selection.
    @discardableResult
    public static func overrideSpeaker(_ enabled: Bool) throws -> Bool {
        let session = LKRTCAudioSession.sharedInstance()
        session.lockForConfiguration()
        defer { session.unlockForConfiguration() }
        guard session.category == AVAudioSession.Category.playAndRecord.rawValue else { return false }
        try session.overrideOutputAudioPort(enabled ? .speaker : .none)
        return true
    }
}

public struct RTCAudioRoutePicker: UIViewRepresentable {
    public init() {}
    public func makeUIView(context: Context) -> AVRoutePickerView { AVRoutePickerView() }
    public func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}

/// Observable output route and interruption state for native media controls.
@MainActor
public final class RTCAudioRouteState: ObservableObject {
    @Published public private(set) var outputs: [AVAudioSessionPortDescription]
    @Published public private(set) var availableInputs: [AVAudioSessionPortDescription]
    @Published public private(set) var supportsSpeakerOverride: Bool
    @Published public private(set) var interrupted = false
    private var observers: [NSObjectProtocol] = []

    public init() {
        let session = AVAudioSession.sharedInstance()
        outputs = session.currentRoute.outputs
        availableInputs = session.availableInputs ?? []
        supportsSpeakerOverride = session.category == .playAndRecord
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session,
                                             queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session,
                                             queue: .main) { [weak self] event in
            guard let code = event.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: code) else { return }
            Task { @MainActor in
                self?.interrupted = type == .began
                self?.refresh()
            }
        })
    }

    private func refresh() {
        let session = AVAudioSession.sharedInstance()
        outputs = session.currentRoute.outputs
        availableInputs = session.availableInputs ?? []
        supportsSpeakerOverride = session.category == .playAndRecord
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }
}
