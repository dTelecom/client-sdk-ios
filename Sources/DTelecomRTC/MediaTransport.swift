import Foundation
import AVFoundation
import UIKit
import DTelecomNative
import LiveKitWebRTC

struct MediaICEServer {
    let urls: [String]
    let username: String
    let credential: String

    /// Keep the credentials associated with each advertised TURN/TLS server.
    static func tlsRelays(_ servers: [MediaICEServer], alreadyRelayOnly: Bool = false) -> [MediaICEServer] {
        var hasOtherRelay = false
        let filtered = servers.compactMap { server -> MediaICEServer? in
            let urls = server.urls.filter { url in
                let parts = URLComponents(string: url)
                switch parts?.scheme?.lowercased() {
                case "turn":
                    hasOtherRelay = true
                    return false
                case "turns":
                    if parts?.queryItems?.contains(where: { $0.name.lowercased() == "transport" && $0.value?.lowercased() == "udp" }) == true {
                        hasOtherRelay = true
                        return false
                    }
                    return true
                default: return false
                }
            }
            return urls.isEmpty ? nil : MediaICEServer(urls: urls, username: server.username, credential: server.credential)
        }
        return alreadyRelayOnly && !hasOtherRelay ? [] : filtered
    }

    fileprivate var native: LKRTCIceServer {
        LKRTCIceServer(urlStrings: urls, username: username, credential: credential)
    }
}

enum MediaError: LocalizedError {
    case setup(String)
    var errorDescription: String? { if case .setup(let detail) = self { return detail }; return nil }
}

private struct MediaCandidate: Codable {
    let candidate: String
    let sdpMLineIndex: Int32
    let sdpMid: String?
}

private struct EncryptedReceiverTrack {
    let stream: String
    let track: LKRTCMediaStreamTrack
    var active = false
}

@MainActor
final class MediaTransport: NSObject {
    static let factory: LKRTCPeerConnectionFactory = {
        let codecs = LKRTCDefaultVideoEncoderFactory()
        let factory = LKRTCPeerConnectionFactory(audioDeviceModuleType: .audioEngine,
            bypassVoiceProcessing: false,
            encoderFactory: LKRTCVideoEncoderFactorySimulcast(primary: codecs, fallback: codecs),
            decoderFactory: LKRTCDefaultVideoDecoderFactory(),
            audioProcessingModule: DTRTCAudioProcessing.shared.module)
        factory.audioDeviceModule.observer = MediaAudioSession.shared
        return factory
    }()

    private let publisher: LKRTCPeerConnection
    private let subscriber: LKRTCPeerConnection
    private let reliable: LKRTCDataChannel
    private let lossy: LKRTCDataChannel
    private var incomingChannels: [LKRTCDataChannel] = []
    private var pendingCandidates: [Bool: [LKRTCIceCandidate]] = [:]
    private var senders: [String: LKRTCRtpSender] = [:]
    private var videoSizes: [String: (Int, Int)] = [:]
    private var camera: MediaCamera?
    private var screen: MediaScreenCapture?
    private var screenTrackId: String?
    private let encryption: MediaEncryption?
    private nonisolated let gateReceivers: Bool
    private var encryptedReceiverTracks: [String: EncryptedReceiverTrack] = [:]
    private let localIdentity: String
    private var closed = false

    var onCandidate: ((Bool, String) -> Void)?
    var onData: ((Data) -> Void)?
    var onState: ((Bool, LKRTCPeerConnectionState) -> Void)?
    var onTrack: ((String, LKRTCMediaStreamTrack) -> Void)?
    var shouldActivateReceiver: ((String, LKRTCMediaStreamTrack) -> Bool)?
    var onEncryptionState: ((String, LKRTCFrameCryptorState) -> Void)?
    var onScreenEnded: (() -> Void)?
    var onTrackRemoved: ((String) -> Void)?

    init(iceServers: [MediaICEServer], localIdentity: String, encryptionKey: String? = nil, relayOnly: Bool = false, requireEncryption: Bool = false) throws {
        self.localIdentity = localIdentity
        self.gateReceivers = requireEncryption || encryptionKey != nil
        self.encryption = gateReceivers ? try MediaEncryption(key: encryptionKey) : nil
        let configuration = LKRTCConfiguration()
        configuration.sdpSemantics = .unifiedPlan
        configuration.continualGatheringPolicy = .gatherContinually
        configuration.iceServers = iceServers.map(\.native)
        if relayOnly { configuration.iceTransportPolicy = .relay }
        let constraints = LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pub = Self.factory.peerConnection(with: configuration, constraints: constraints, delegate: nil),
              let sub = Self.factory.peerConnection(with: configuration, constraints: constraints, delegate: nil) else {
            throw MediaError.setup("Could not initialize the room media transports.")
        }
        publisher = pub
        subscriber = sub
        let reliableConfig = LKRTCDataChannelConfiguration()
        reliableConfig.isOrdered = true
        let lossyConfig = LKRTCDataChannelConfiguration()
        lossyConfig.isOrdered = true
        lossyConfig.maxRetransmits = 0
        guard let reliable = pub.dataChannel(forLabel: "_reliable", configuration: reliableConfig),
              let lossy = pub.dataChannel(forLabel: "_lossy", configuration: lossyConfig) else {
            sub.close()
            pub.close()
            throw MediaError.setup("Could not create the room data channels.")
        }
        self.reliable = reliable
        self.lossy = lossy
        super.init()
        reliable.delegate = self
        lossy.delegate = self
        pub.delegate = self
        sub.delegate = self
        encryption?.onState = { [weak self] stream, state in self?.onEncryptionState?(stream, state) }
    }

    func updateICEServers(_ servers: [MediaICEServer], forceRelay: Bool = false) throws {
        for pc in [publisher, subscriber] {
            let configuration = pc.configuration
            configuration.iceServers = servers.map(\.native)
            if forceRelay { configuration.iceTransportPolicy = .relay }
            guard pc.setConfiguration(configuration) else { throw MediaError.setup("Could not update room ICE servers.") }
        }
    }

    func updateEncryptionKey(_ key: String) throws {
        guard let encryption else { throw MediaError.setup("This room was created without media encryption.") }
        try encryption.setKey(key)
    }

    var dataChannels: [(label: String, id: Int32, publisher: Bool)] {
        ([reliable, lossy].map { ($0.label, $0.channelId, true) } +
            incomingChannels.map { ($0.label, $0.channelId, false) }).filter { $0.1 >= 0 }
    }

    func publisherOffer(iceRestart: Bool = false) async throws -> String {
        if iceRestart { publisher.restartIce() }
        let offer = try await publisher.offer(for: LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        try await publisher.setLocalDescription(offer)
        return offer.sdp
    }

    func answerSubscriber(offer: String) async throws -> String {
        if let encryption { try await encryption.reserveReceivers(offer: offer, peer: subscriber, factory: Self.factory) }
        try await subscriber.setRemoteDescription(LKRTCSessionDescription(type: .offer, sdp: offer))
        try await drainCandidates(publisher: false)
        let answer = try await subscriber.answer(for: LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        try await subscriber.setLocalDescription(answer)
        refreshReceivers()
        return answer.sdp
    }

    // Signaling and native track callbacks arrive independently. Reconcile from both paths.
    func refreshReceivers() {
        guard !closed, let encryption else { return }
        for (receiverID, incoming) in encryptedReceiverTracks {
            let prepared = encryption.hasPreparedReceiver(receiverID, stream: incoming.stream, track: incoming.track)
            let admitted = prepared && shouldActivateReceiver?(incoming.stream, incoming.track) == true
            if incoming.track.isEnabled != admitted { incoming.track.isEnabled = admitted }
            guard incoming.active != admitted else { continue }
            encryptedReceiverTracks[receiverID]?.active = admitted
            if admitted { onTrack?(incoming.stream, incoming.track) }
            else { onTrackRemoved?(incoming.track.trackId) }
        }
    }

    func applyPublisher(answer: String) async throws {
        try await publisher.setRemoteDescription(LKRTCSessionDescription(type: .answer, sdp: answer))
        try await drainCandidates(publisher: true)
    }

    func addCandidate(_ json: String, publisher isPublisher: Bool) async throws {
        let info = try JSONDecoder().decode(MediaCandidate.self, from: Data(json.utf8))
        guard !info.candidate.isEmpty else { return }
        let candidate = LKRTCIceCandidate(sdp: info.candidate, sdpMLineIndex: info.sdpMLineIndex, sdpMid: info.sdpMid)
        let peer = isPublisher ? publisher : subscriber
        if peer.remoteDescription == nil {
            pendingCandidates[isPublisher, default: []].append(candidate)
        } else {
            try await peer.add(candidate)
        }
    }

    private func drainCandidates(publisher isPublisher: Bool) async throws {
        let peer = isPublisher ? publisher : subscriber
        for candidate in pendingCandidates.removeValue(forKey: isPublisher) ?? [] {
            try await peer.add(candidate)
        }
    }

    func isDataOpen(reliable: Bool) -> Bool { (reliable ? self.reliable : lossy).readyState == .open }

    func send(_ data: Data, reliable: Bool) throws {
        let channel = reliable ? self.reliable : lossy
        guard channel.readyState == .open, channel.sendData(LKRTCDataBuffer(data: data, isBinary: true)) else {
            throw MediaError.setup("The room data channel is unavailable.")
        }
    }

    func makeVideoSource(width: Int = 1280, height: Int = 720) -> (source: LKRTCVideoSource, track: LKRTCVideoTrack) {
        let source = Self.factory.videoSource()
        let track = Self.factory.videoTrack(with: source, trackId: UUID().uuidString)
        videoSizes[track.trackId] = (width, height)
        return (source, track)
    }

    func statistics() async -> (publisher: LKRTCStatisticsReport, subscriber: LKRTCStatisticsReport) {
        let pub = await publisher.statistics()
        let sub = await subscriber.statistics()
        return (pub, sub)
    }

    func prepareMic() async throws -> LKRTCMediaStreamTrack {
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw MediaError.setup("Microphone permission is required.")
        }
        return Self.factory.audioTrack(withTrackId: UUID().uuidString)
    }

    func prepareCamera() async throws -> LKRTCMediaStreamTrack {
        if let camera { return camera.track }
        let capture = MediaCamera(factory: Self.factory)
        try await capture.start()
        guard !closed else { capture.stop(); throw CancellationError() }
        videoSizes[capture.track.trackId] = capture.dimensions
        camera = capture
        return capture.track
    }

    func adoptCameraPreview(_ preview: RTCCameraPreview) throws {
        guard !closed, camera == nil, let capture = preview.takeCapture() else {
            throw MediaError.setup("Start a camera preview before passing it to a new publication.")
        }
        videoSizes[capture.track.trackId] = capture.dimensions
        camera = capture
    }

    func switchCamera() async throws {
        guard let camera else { throw MediaError.setup("Start the camera before switching lenses.") }
        try await camera.switchCamera()
    }

    func prepareScreen() async throws -> LKRTCMediaStreamTrack {
        let capture = MediaScreenCapture(factory: Self.factory)
        capture.onEnded = { [weak self, weak capture] in
            guard let self, let capture, self.screen === capture, !self.closed else { return }
            self.onScreenEnded?()
        }
        let track = try await capture.start()
        guard !closed else { capture.stop(); throw CancellationError() }
        let bounds = UIScreen.main.nativeBounds
        videoSizes[track.trackId] = (Int(bounds.width), Int(bounds.height))
        screen = capture
        screenTrackId = track.trackId
        return track
    }

    func setCaptureEnabled(_ enabled: Bool, track: LKRTCMediaStreamTrack) async throws {
        if track === camera?.track, let camera {
            if enabled { try await camera.resume() } else { await camera.pause() }
        }
        track.isEnabled = enabled
    }

    private func mediaLayers(for track: LKRTCMediaStreamTrack, options: RTCVideoPublishOptions) -> [MediaVideoLayer] {
        guard track.kind == "video" else { return [] }
        let size = videoSizes[track.trackId] ?? (1280, 720)
        return MediaVideoLayer.layers(width: size.0, height: size.1, screen: track.trackId == screenTrackId, options: options)
    }

    func videoLayers(for track: LKRTCMediaStreamTrack, options: RTCVideoPublishOptions) -> [Livekit_VideoLayer] {
        mediaLayers(for: track, options: options).map(\.signal)
    }

    func publish(_ track: LKRTCMediaStreamTrack, options video: RTCVideoPublishOptions = .init()) throws {
        guard !closed, senders[track.trackId] == nil else { throw MediaError.setup("Track cannot be published twice.") }
        let options = LKRTCRtpTransceiverInit()
        options.direction = encryption == nil ? .sendOnly : .inactive
        // The SDP MSID is an opaque media-stream token. Participant identities may contain whitespace.
        options.streamIds = [UUID().uuidString]
        options.sendEncodings = mediaLayers(for: track, options: video).map(\.encoding)
        guard let transceiver = publisher.addTransceiver(with: track, init: options) else {
            throw MediaError.setup("Could not create the media sender.")
        }
        do {
            let codecs = Self.factory.rtpSenderCapabilities(forKind: track.kind).codecs
            if track.kind == "video" {
                let preferred = codecs.filter { $0.name.caseInsensitiveCompare(video.codec.rawValue) == .orderedSame }
                guard !preferred.isEmpty else { throw MediaError.setup("Selected video codec is unavailable.") }
                try setCodecs(preferred + codecs.filter { !preferred.contains($0) }, on: transceiver)
            } else if encryption != nil {
                try setCodecs(codecs.filter { $0.name.caseInsensitiveCompare("red") != .orderedSame }, on: transceiver)
            }
            try encryption?.protectSender(transceiver, track: track, identity: localIdentity, factory: Self.factory)
            senders[track.trackId] = transceiver.sender
        } catch {
            _ = publisher.removeTrack(transceiver.sender)
            throw error
        }
    }

    private func setCodecs(_ codecs: [LKRTCRtpCodecCapability], on transceiver: LKRTCRtpTransceiver) throws {
        try transceiver.setCodecPreferences(codecs, error: ())
    }

    func setPublishingQualities(_ qualities: [Livekit_SubscribedQuality], track: LKRTCMediaStreamTrack) {
        guard let sender = senders[track.trackId] else { return }
        let params = sender.parameters
        var changed = false
        for encoding in params.encodings {
            let quality: Livekit_VideoQuality
            switch encoding.rid {
            case "q": quality = .low
            case "h": quality = .medium
            default: quality = .high
            }
            guard let state = qualities.first(where: { $0.quality == quality }), state.enabled != encoding.isActive else { continue }
            encoding.isActive = state.enabled
            changed = true
        }
        if changed { sender.parameters = params }
    }

    func unpublish(_ track: LKRTCMediaStreamTrack) {
        videoSizes.removeValue(forKey: track.trackId)
        if let sender = senders.removeValue(forKey: track.trackId) { _ = publisher.removeTrack(sender) }
        encryption?.releaseSender(track.trackId)
        if track.trackId == camera?.track.trackId { camera?.stop(); camera = nil }
        if track.trackId == screenTrackId { screen?.stop(); screen = nil; screenTrackId = nil }
    }

    func close() {
        guard !closed else { return }
        closed = true
        publisher.delegate = nil
        subscriber.delegate = nil
        for channel in [reliable, lossy] + incomingChannels { channel.delegate = nil; channel.close() }
        camera?.stop()
        screen?.stop()
        for incoming in encryptedReceiverTracks.values { incoming.track.isEnabled = false }
        encryptedReceiverTracks.removeAll()
        shouldActivateReceiver = nil
        publisher.close()
        subscriber.close()
        encryption?.close()
        senders.removeAll()
        pendingCandidates.removeAll()
        incomingChannels.removeAll()
    }
}

extension MediaTransport: LKRTCPeerConnectionDelegate, LKRTCDataChannelDelegate {
    nonisolated func peerConnection(_ pc: LKRTCPeerConnection, didChange state: LKRTCSignalingState) {}
    nonisolated func peerConnection(_ pc: LKRTCPeerConnection, didAdd stream: LKRTCMediaStream) {}
    nonisolated func peerConnection(_ pc: LKRTCPeerConnection, didRemove stream: LKRTCMediaStream) {}
    nonisolated func peerConnectionShouldNegotiate(_ pc: LKRTCPeerConnection) {}
    nonisolated func peerConnection(_ pc: LKRTCPeerConnection, didChange state: LKRTCIceConnectionState) {}
    nonisolated func peerConnection(_ pc: LKRTCPeerConnection, didChange state: LKRTCIceGatheringState) {}
    nonisolated func peerConnection(_ pc: LKRTCPeerConnection, didRemove candidates: [LKRTCIceCandidate]) {}

    nonisolated func peerConnection(_ pc: LKRTCPeerConnection, didChange state: LKRTCPeerConnectionState) {
        Task { @MainActor in if !closed { onState?(pc === publisher, state) } }
    }

    nonisolated func peerConnection(_ pc: LKRTCPeerConnection, didGenerate candidate: LKRTCIceCandidate) {
        let info = MediaCandidate(candidate: candidate.sdp, sdpMLineIndex: candidate.sdpMLineIndex, sdpMid: candidate.sdpMid)
        guard let bytes = try? JSONEncoder().encode(info) else { return }
        Task { @MainActor in if !closed { onCandidate?(pc === publisher, String(decoding: bytes, as: UTF8.self)) } }
    }

    nonisolated func peerConnection(_ pc: LKRTCPeerConnection, didOpen channel: LKRTCDataChannel) {
        guard ["_reliable", "_lossy"].contains(channel.label) else { channel.close(); return }
        channel.delegate = self
        Task { @MainActor in if !closed { incomingChannels.append(channel) } }
    }

    nonisolated func peerConnection(_ pc: LKRTCPeerConnection, didAdd receiver: LKRTCRtpReceiver, streams: [LKRTCMediaStream]) {
        guard let track = receiver.track else { return }
        // As in the RN bridge, gate native playout on the WebRTC thread, before app callbacks.
        if gateReceivers { track.isEnabled = false }
        guard let stream = streams.first?.streamId else { return }
        DispatchQueue.main.async { [self] in
            guard !closed, pc === subscriber else { return }
            guard let encryption else { onTrack?(stream, track); return }
            let id = receiver.receiverId
            encryption.observe(receiver: receiver, stream: stream)
            if let previous = encryptedReceiverTracks[id], previous.active {
                previous.track.isEnabled = false
                onTrackRemoved?(previous.track.trackId)
            }
            encryptedReceiverTracks[id] = EncryptedReceiverTrack(stream: stream, track: track)
            refreshReceivers()
        }
    }

    nonisolated func peerConnection(_ pc: LKRTCPeerConnection, didRemove receiver: LKRTCRtpReceiver) {
        DispatchQueue.main.async { [self] in
            guard !closed, pc === subscriber else { return }
            if gateReceivers {
                if let old = encryptedReceiverTracks.removeValue(forKey: receiver.receiverId) {
                    old.track.isEnabled = false
                    if old.active { onTrackRemoved?(old.track.trackId) }
                }
            } else if let id = receiver.track?.trackId { onTrackRemoved?(id) }
        }
    }

    nonisolated func dataChannelDidChangeState(_ dataChannel: LKRTCDataChannel) {}
    nonisolated func dataChannel(_ dataChannel: LKRTCDataChannel, didReceiveMessageWith buffer: LKRTCDataBuffer) {
        guard buffer.isBinary else { return }
        Task { @MainActor in if !closed { onData?(buffer.data) } }
    }
}
