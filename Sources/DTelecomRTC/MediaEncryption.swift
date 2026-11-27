import Foundation
import LiveKitWebRTC

// Receiver reservation follows dTelecom/react-native-webrtc 150.2.0, RTCEncryptedReceiverOffer.ts.
struct MediaReceiverBinding: Equatable {
    let kind: String
    let publication: String?
}

struct MediaReservation {
    let sdp: String
    let pending: [String: MediaReceiverBinding]

    static func make(_ sdp: String, existing: [String: MediaReceiverBinding]) throws -> MediaReservation? {
        let delimiter = sdp.contains("\r\n") ? "\r\n" : "\n"
        let lines = sdp.components(separatedBy: delimiter)
        var sections: [[String]] = [[]]
        for line in lines {
            if line.hasPrefix("m=") { sections.append([]) }
            sections[sections.count - 1].append(line)
        }
        let directions = ["a=sendrecv", "a=sendonly", "a=recvonly", "a=inactive"]
        let sessionDirection = sections[0].first(where: directions.contains)
        var mids: Set<String> = []
        var pending: [String: MediaReceiverBinding] = [:]
        for index in 1..<sections.count {
            var section = sections[index]
            let header = section[0].dropFirst(2).split(separator: " ")
            guard let kind = header.first, kind == "audio" || kind == "video" else { continue }
            guard header.count >= 3, let port = header[1].split(separator: "/").first.flatMap({ UInt16($0) }) else {
                throw MediaError.setup("Malformed encrypted media offer.")
            }
            if port == 0 && !section.contains("a=bundle-only") { continue }
            let identifiers = section.filter { $0.hasPrefix("a=mid:") }
            let mid = identifiers.first.map { String($0.dropFirst(6)) } ?? ""
            let mediaDirections = section.filter(directions.contains)
            guard identifiers.count == 1, !mid.isEmpty, !mid.contains(where: { $0.isWhitespace }),
                  mids.insert(mid).inserted, mediaDirections.count <= 1 else {
                throw MediaError.setup("Encrypted media sections require unique MIDs and directions.")
            }
            let direction = mediaDirections.first ?? sessionDirection
            let sending = direction != "a=recvonly" && direction != "a=inactive"
            let publication = kind == "audio" && sending ? try audioPublication(in: section) : nil
            let binding = MediaReceiverBinding(kind: String(kind), publication: publication)
            if let previous = existing[mid], previous.kind == binding.kind,
               !sending || previous.publication == publication { continue }
            pending[mid] = binding
            if let position = section.firstIndex(where: directions.contains) { section[position] = "a=inactive" }
            else { section.insert("a=inactive", at: 1) }
            sections[index] = section
        }
        guard !pending.isEmpty else { return nil }
        return MediaReservation(sdp: sections.flatMap { $0 }.joined(separator: delimiter), pending: pending)
    }

    private static func audioPublication(in section: [String]) throws -> String? {
        var values = section.compactMap { $0.hasPrefix("a=msid:") ? String($0.dropFirst(7)) : nil }
        if values.isEmpty {
            values = section.compactMap {
                guard $0.hasPrefix("a=ssrc:"), let range = $0.range(of: #"\s+msid:"#,
                                                                    options: .regularExpression) else { return nil }
                return String($0[range.upperBound...])
            }
        }
        let fields = values.map { $0.split(whereSeparator: { $0.isWhitespace }) }
        let packed = Set(fields.compactMap { $0.first }.filter { $0.contains("|") })
        let found = packed.isEmpty ? Set(fields.compactMap { $0.dropFirst().first }) : packed
        guard found.count <= 1 else { throw MediaError.setup("Conflicting audio publication IDs in the offer.") }
        return found.first.map(String.init)
    }
}

@MainActor
final class MediaEncryption: NSObject, LKRTCFrameCryptorDelegate {
    private let provider: LKRTCFrameCryptorKeyProvider
    private var senders: [String: LKRTCFrameCryptor] = [:]
    private var receivers: [String: (binding: MediaReceiverBinding, id: String, cryptor: LKRTCFrameCryptor)] = [:]
    private var streams: [String: String] = [:]
    var onState: ((String, LKRTCFrameCryptorState) -> Void)?

    private(set) var hasKey = false

    init(key: String?) throws {
        provider = LKRTCFrameCryptorKeyProvider(ratchetSalt: Data("LKFrameEncryptionKey".utf8),
            ratchetWindowSize: 8, sharedKeyMode: true, uncryptedMagicBytes: nil, failureTolerance: 0,
            keyRingSize: 16, discardFrameWhenCryptorNotReady: true, keyDerivationAlgorithm: .PBKDF2, keySize: 128)
        super.init()
        if let key { try setKey(key) }
    }

    func setKey(_ key: String) throws {
        guard !key.isEmpty else { throw MediaError.setup("Supply a nonempty media encryption key.") }
        provider.setSharedKey(Data(key.utf8), with: 0)
        hasKey = true
    }

    func reserveReceivers(offer: String, peer: LKRTCPeerConnection, factory: LKRTCPeerConnectionFactory) async throws {
        let activeMids = Dictionary(uniqueKeysWithValues: peer.transceivers.filter { !$0.isStopped }
            .compactMap { t -> (String, MediaReceiverBinding)? in
                guard let entry = receivers[t.mid], entry.id == t.receiver.receiverId else { return nil }
                return (t.mid, entry.binding)
            })
        guard let reservation = try MediaReservation.make(offer, existing: activeMids) else { return }
        try await peer.setRemoteDescription(LKRTCSessionDescription(type: .offer, sdp: reservation.sdp))
        for (mid, binding) in reservation.pending {
            guard let transceiver = peer.transceivers.first(where: { !$0.isStopped && $0.mid == mid }),
                  let track = transceiver.receiver.track, track.kind == binding.kind else {
                throw MediaError.setup("Could not reserve a receiver for encrypted media.")
            }
            // Replace the cryptor while this newly assigned MID is still inactive.
            let receiverKey = "receiver/" + transceiver.receiver.receiverId
            if let old = receivers.removeValue(forKey: mid) {
                old.cryptor.delegate = nil
                if hasKey {
                    let activeKey = provider.exportSharedKey(0)
                    guard !activeKey.isEmpty else { throw MediaError.setup("Could not restore the encrypted receiver.") }
                    provider.setKey(activeKey, with: 0, forParticipant: receiverKey)
                }
            }
            guard let cryptor = LKRTCFrameCryptor(factory: factory, rtpReceiver: transceiver.receiver,
                participantId: receiverKey,
                algorithm: .aesGcm, keyProvider: provider) else {
                throw MediaError.setup("Could not protect the media receiver.")
            }
            cryptor.delegate = self
            cryptor.enabled = true
            receivers[mid] = (binding, transceiver.receiver.receiverId, cryptor)
        }
    }

    func protectSender(_ transceiver: LKRTCRtpTransceiver, track: LKRTCMediaStreamTrack,
                       identity: String, factory: LKRTCPeerConnectionFactory) throws {
        guard hasKey else { throw MediaError.setup("Supply the media encryption key before publishing.") }
        guard let cryptor = LKRTCFrameCryptor(factory: factory, rtpSender: transceiver.sender,
            participantId: "sender/" + identity, algorithm: .aesGcm, keyProvider: provider) else {
            throw MediaError.setup("Could not protect the media sender.")
        }
        cryptor.delegate = self
        cryptor.enabled = true
        senders[track.trackId] = cryptor
        var error: NSError?
        transceiver.setDirection(.sendOnly, error: &error)
        if let error { throw error }
    }

    func observe(receiver: LKRTCRtpReceiver, stream: String) {
        streams[receiver.receiverId] = stream
    }

    func hasPreparedReceiver(_ id: String, stream: String, track: LKRTCMediaStreamTrack) -> Bool {
        receivers.values.contains { entry in
            entry.id == id && entry.cryptor.enabled && entry.binding.kind == track.kind &&
                (entry.binding.publication == nil || entry.binding.publication == stream ||
                    entry.binding.publication == track.trackId)
        }
    }

    func releaseSender(_ id: String) { senders.removeValue(forKey: id)?.delegate = nil }
    func close() {
        for cryptor in senders.values { cryptor.delegate = nil }
        for entry in receivers.values { entry.cryptor.delegate = nil }
        senders.removeAll()
        receivers.removeAll()
        streams.removeAll()
        onState = nil
    }

    nonisolated func frameCryptor(_ cryptor: LKRTCFrameCryptor, didStateChangeWithParticipantId id: String,
                                  with state: LKRTCFrameCryptorState) {
        Task { @MainActor in
            let receiver = receivers.values.first { $0.cryptor === cryptor }
            let sender = senders.first { $0.value === cryptor }
            guard receiver != nil || sender != nil else { return }
            let target = receiver?.binding.publication ?? receiver.flatMap { streams[$0.id] } ?? sender?.key ?? id
            switch state {
            case .ok, .decryptionFailed, .missingKey, .encryptionFailed, .internalError:
                onState?(target, state)
            default: break
            }
        }
    }
}

// Mute and unpublish signals may follow the last Opus packets. Give each microphone
// its own signaling grace period, as in the released RN example's remoteAudioWarnings.
@MainActor
final class RemoteMicrophoneFailure {
    private var timer: Task<Void, Never>?
    private var presented = false

    func refresh(muted: Bool, present: @escaping () -> Void) {
        if muted { cancel(); return }
        guard timer == nil, !presented else { return }
        timer = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
            guard let self else { return }
            timer = nil
            presented = true
            present()
        }
    }

    func cancel() {
        timer?.cancel()
        timer = nil
        presented = false
    }

    deinit { timer?.cancel() }
}
