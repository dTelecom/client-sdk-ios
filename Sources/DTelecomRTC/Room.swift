import Combine
import Foundation
import LiveKitWebRTC
import SwiftProtobuf

/// A dTelecom room using the project's grant and the signaling endpoints supplied by its issuer.
@MainActor
public final class Room: ObservableObject {
    @Published public private(set) var connectionState: RoomConnectionState = .disconnected
    @Published public private(set) var participants: [RoomParticipant] = []
    @Published public private(set) var localParticipant: RoomParticipant?
    @Published public private(set) var name = ""
    @Published public private(set) var metadata = ""
    @Published public private(set) var microphoneEnabled = false
    @Published public private(set) var cameraEnabled = false
    @Published public private(set) var screenShareEnabled = false
    @Published public private(set) var lastError: String?
    @Published public private(set) var lastEncryptionError: String?
    public private(set) var connectedURL: URL?
    public var videoOptions = RTCVideoPublishOptions()
    /// Pause unused local simulcast layers when instructed by the room.
    public var dynacast = false
    private let dataSubject = PassthroughSubject<RoomDataMessage, Never>()
    /// Receive room data from multiple independent observers.
    public var dataMessages: AnyPublisher<RoomDataMessage, Never> { dataSubject.eraseToAnyPublisher() }
    public var onData: ((RoomDataMessage) -> Void)?
    public var onEncryptionError: ((String, String) -> Void)?

    private var token = ""
    private var endpoints: [URL] = []
    private var generation = UUID()
    private var key: String?
    private var signal: SignalConnection?
    private(set) var media: MediaTransport?
    var cameraProvider: ((MediaTransport) async throws -> LKRTCMediaStreamTrack)?
    private var readTask: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var pingInterval = 0
    private var pingTimeout = 0
    private var lastPong = Date()
    private var subscriberPrimary = true
    private var canResume = true
    private var primaryState = LKRTCPeerConnectionState.new
    private var publisherNegotiated = false
    private var outstandingOffer = false
    private var lastOffer = ""
    private var lastAnswer = ""
    private let relayOnly: Bool
    private let requireEncryption: Bool
    private var failure: Error?
    private var localInfo: Livekit_ParticipantInfo?
    private var nativeTracks: [String: LKRTCMediaStreamTrack] = [:]
    private var acknowledgements: [String: Livekit_TrackPublishedResponse] = [:]
    private var published: [RoomTrackSource: Livekit_TrackPublishedResponse] = [:]
    private var pendingSources: Set<RoomTrackSource> = []
    private var pendingCIDs: Set<String> = []
    private var unsubscribed: Set<String> = []
    private let trackSettings = RoomTrackSettings()
    private var restorePreferences: [RoomTrackIdentity: RoomTrackPreferences] = [:]
    private var warnings: [String: String] = [:]
    private var microphoneFailures: [String: RemoteMicrophoneFailure] = [:]
    private var unprotectedPublications = Set<String>()
    private static let unprotectedMessage = "This track does not use the room’s required media encryption."

    private func refreshEncryptionWarning() {
        let message = unprotectedPublications.isEmpty ? warnings.values.first : Self.unprotectedMessage
        if message != lastEncryptionError { lastEncryptionError = message }
    }

    /// Set requireEncryption when the app will deliver the media key after admission.
    public init(relayOnly: Bool = false, requireEncryption: Bool = false) {
        self.relayOnly = relayOnly
        self.requireEncryption = requireEncryption
    }

    deinit {
        readTask?.cancel()
        heartbeat?.cancel()
        reconnectTask?.cancel()
        let socket = signal
        let transport = media
        Task { @MainActor in
            socket?.close()
            transport?.close()
        }
    }

    public func setEncryptionKey(_ key: String) throws {
        guard !key.isEmpty else { throw RoomError.invalidKey }
        if let media {
            guard self.key != nil || published.isEmpty else {
                throw RoomError.refused("Enable media encryption before publishing.")
            }
            try media.updateEncryptionKey(key)
        }
        self.key = key
    }

    public func connect(url: URL, token: String, fallbackURLs: [URL] = []) async throws {
        guard connectionState == .disconnected else { throw RoomError.refused("This room already has a session.") }
        let ordered = try SignalEndpoints(primary: url, alternatives: fallbackURLs).ordered
        guard !token.isEmpty else { throw RoomError.permissionDenied }
        self.token = token
        endpoints = ordered
        let session = UUID()
        generation = session
        connectionState = .connecting
        lastError = nil
        do {
            try await joinRanked(ordered, generation: session)
            try check(session)
            connectionState = .connected
        } catch {
            if generation == session {
                finish()
                lastError = error is CancellationError ? nil : error.localizedDescription
            }
            throw error
        }
    }

    public func disconnect() async {
        let old = signal
        // Invalidate room operations before awaiting the leave request. A new session owns its own socket.
        finish(closeSignal: false)
        if let old {
            try? await old.send(.leave(.init()))
            old.close()
        }
    }

    private func check(_ session: UUID) throws {
        try Task.checkCancellation()
        guard session == generation else { throw CancellationError() }
    }

    private func tearDownTransport(closeSignal: Bool = true) {
        readTask?.cancel()
        heartbeat?.cancel()
        readTask = nil
        heartbeat = nil
        trackSettings.reset()
        if closeSignal { signal?.close() }
        signal = nil
        let old = media
        media = nil
        old?.close()
        failure = nil
        primaryState = .new
        outstandingOffer = false
        publisherNegotiated = false
        acknowledgements.removeAll()
        published.removeAll()
        pendingSources.removeAll()
        pendingCIDs.removeAll()
        nativeTracks.removeAll()
        lastAnswer = ""
        lastOffer = ""
        localInfo = nil
        localParticipant = nil
        participants = []
        microphoneEnabled = false
        cameraEnabled = false
        screenShareEnabled = false
        warnings = [:]
        for failure in microphoneFailures.values { failure.cancel() }
        microphoneFailures.removeAll()
        unprotectedPublications = []
        lastEncryptionError = nil
        connectedURL = nil
    }

    private func finish(closeSignal: Bool = true) {
        generation = UUID()
        reconnectTask?.cancel()
        reconnectTask = nil
        tearDownTransport(closeSignal: closeSignal)
        key = nil
        endpoints = []
        token = ""
        unsubscribed = []
        restorePreferences = [:]
        name = ""
        metadata = ""
        connectionState = .disconnected
    }

    private func joinRanked(_ urls: [URL], generation session: UUID) async throws {
        var last: Error = RoomError.unavailable
        var mayRetryInitialMedia = connectionState == .connecting
        for endpoint in urls {
            try check(session)
            tearDownTransport()
            let socket = try SignalConnection(endpoint: endpoint, token: token)
            signal = socket
            do {
                let response = try await socket.open()
                try check(session)
                guard case let .join(join) = response.message, !join.participant.sid.isEmpty else {
                    throw RoomError.invalidSignal
                }
                try configure(join, socket: socket)
                startReader(socket)
                startHeartbeat(socket)
                if !subscriberPrimary { try await negotiate() }
                do {
                    try await wait(until: { self.primaryState == .connected || self.primaryState == .failed }, session: session)
                    guard primaryState == .connected else { throw RoomError.unavailable }
                } catch let firstFailure as RoomError {
                    // A heartbeat or signal failure also breaks the wait. Only retry a failed media path.
                    guard mayRetryInitialMedia, canResume, failure == nil, firstFailure.permitsNextEndpoint else { throw firstFailure }
                    let tls = MediaICEServer.tlsRelays(Self.ice(join.iceServers),
                        alreadyRelayOnly: relayOnly || join.clientConfiguration.forceRelay == .enabled)
                    guard !tls.isEmpty else { throw firstFailure }
                    mayRetryInitialMedia = false
                    trackSettings.pause()
                    readTask?.cancel()
                    heartbeat?.cancel()
                    socket.close()
                    primaryState = .new
                    do {
                        try await resume(at: endpoint, session: session, initialTLS: tls)
                    } catch is MediaError {
                        // Configuration of the native peers can fail even when another ranked node is reachable.
                        throw firstFailure
                    } catch is URLError {
                        try check(session)
                        throw firstFailure
                    }
                }
                connectedURL = endpoint
                return
            } catch {
                try check(session)
                socket.close()
                last = error
                guard (error as? RoomError)?.permitsNextEndpoint == true else { throw error }
            }
        }
        throw last
    }

    private func configure(_ join: Livekit_JoinResponse, socket: SignalConnection) throws {
        useTrackSettingsSocket(socket)
        localInfo = join.participant
        localParticipant = RoomParticipant(join.participant)
        participants = join.otherParticipants.filter { $0.state != .disconnected }.map { RoomParticipant($0) }
        sortParticipants()
        name = join.room.name
        metadata = join.room.metadata
        pingInterval = Int(join.pingInterval)
        pingTimeout = Int(join.pingTimeout)
        subscriberPrimary = join.subscriberPrimary
        canResume = join.clientConfiguration.resumeConnection != .disabled
        let transport = try MediaTransport(iceServers: Self.ice(join.iceServers), localIdentity: join.participant.identity,
                                           encryptionKey: key, relayOnly: relayOnly || join.clientConfiguration.forceRelay == .enabled,
                                           requireEncryption: requireEncryption)
        media = transport
        transport.onCandidate = { [weak self, weak transport] publisher, json in
            guard let self, let transport, self.media === transport, let signal = self.signal else { return }
            var trickle = Livekit_TrickleRequest()
            trickle.candidateInit = json
            trickle.target = publisher ? .publisher : .subscriber
            Task { @MainActor [weak self] in
                do { try await signal.send(.trickle(trickle)) }
                catch { self?.transportFailed(error, socket: signal) }
            }
        }
        transport.onState = { [weak self, weak transport] publisher, state in
            guard let self, let transport, self.media === transport else { return }
            let primary = publisher != self.subscriberPrimary
            if primary { self.primaryState = state }
            if state == .failed, !(primary && self.connectionState == .connecting), let signal = self.signal {
                self.transportFailed(RoomError.unavailable, socket: signal)
            }
        }
        transport.onData = { [weak self, weak transport] data in
            guard let self, let transport, self.media === transport else { return }
            self.receivedData(data)
        }
        transport.shouldActivateReceiver = { [weak self, weak transport] streamID, track in
            guard let self, let transport, self.media === transport else { return false }
            let status = RoomReceiverAdmission.evaluate(streamID: streamID, nativeID: track.trackId,
                                                       kind: track.kind, participants: self.participants)
            switch status {
            case .awaitingPublication: return false
            case let .denied(id, muted):
                if !muted && self.unprotectedPublications.insert(id).inserted {
                    self.refreshEncryptionWarning()
                    self.onEncryptionError?(id, Self.unprotectedMessage)
                }
                return false
            case let .allowed(id):
                if self.unprotectedPublications.remove(id) != nil { self.refreshEncryptionWarning() }
                return true
            }
        }
        transport.onTrack = { [weak self, weak transport] streamID, track in
            guard let self, let transport, self.media === transport else { return }
            let ids = streamID.split(separator: "|", maxSplits: 1)
            let id = ids.count == 2 ? String(ids[1]) : track.trackId
            self.nativeTracks[id] = track
            self.objectWillChange.send()
        }
        transport.onScreenEnded = { [weak self, weak transport] in
            Task { @MainActor [weak self, weak transport] in
                guard let self, let transport, self.media === transport else { return }
                do { try await self.unpublish(.screenShare) }
                catch { if self.media === transport { self.lastError = error.localizedDescription } }
            }
        }
        transport.onTrackRemoved = { [weak self, weak transport] trackID in
            guard let self, let transport, self.media === transport,
                  let sid = self.nativeTracks.first(where: { $0.value.trackId == trackID })?.key else { return }
            self.nativeTracks.removeValue(forKey: sid)
            self.clearCryptorWarning(sid)
            self.refreshEncryptionWarning()
            self.objectWillChange.send()
        }
        transport.onEncryptionState = { [weak self, weak transport] track, state in
            guard let self, let transport, self.media === transport else { return }
            let id = track.split(separator: "|", maxSplits: 1).last.map(String.init) ?? track
            let sid = self.nativeTracks.first { $0.value.trackId == id }?.key ?? id
            if state == .ok { self.clearCryptorWarning(sid) }
            else if let remote = self.participants.lazy.flatMap(\.publications).first(where: { $0.id == sid }),
                    remote.source == .microphone, state == .decryptionFailed {
                if self.microphoneFailures[sid] == nil { self.microphoneFailures[sid] = RemoteMicrophoneFailure() }
                self.refreshMicrophoneWarning(remote)
            } else {
                let publications = self.participants.flatMap(\.publications) + (self.localParticipant?.publications ?? [])
                guard let publication = publications.first(where: { $0.id == sid }), !publication.muted else { return }
                self.showCryptorWarning(sid)
            }
            self.refreshEncryptionWarning()
        }
    }

    private func clearCryptorWarning(_ sid: String) {
        microphoneFailures.removeValue(forKey: sid)?.cancel()
        warnings.removeValue(forKey: sid)
    }

    private func showCryptorWarning(_ sid: String) {
        let detail = "Media encryption failed. Check the shared room key."
        guard warnings[sid] != detail else { return }
        warnings[sid] = detail
        refreshEncryptionWarning()
        onEncryptionError?(sid, detail)
    }

    private func refreshMicrophoneWarning(_ publication: RoomPublication) {
        let sid = publication.id
        microphoneFailures[sid]?.refresh(muted: publication.muted) { [weak self] in
            guard let self, let current = self.participants.lazy.flatMap(\.publications).first(where: { $0.id == sid }),
                  current.source == .microphone, !current.muted else { return }
            self.showCryptorWarning(sid)
        }
    }

    private static func ice(_ servers: [Livekit_ICEServer]) -> [MediaICEServer] {
        servers.map { MediaICEServer(urls: $0.urls, username: $0.username, credential: $0.credential) }
    }

    private func startReader(_ socket: SignalConnection) {
        readTask?.cancel()
        readTask = Task { [weak self, weak socket] in
            guard let socket else { return }
            while !Task.isCancelled {
                do {
                    let response = try await socket.receive()
                    guard let self, self.signal === socket else { return }
                    try await self.handle(response, socket: socket)
                } catch {
                    if !Task.isCancelled { self?.transportFailed(error, socket: socket) }
                    return
                }
            }
        }
    }

    private func startHeartbeat(_ socket: SignalConnection) {
        heartbeat?.cancel()
        lastPong = Date()
        guard pingInterval > 0, pingTimeout > 0 else { return }
        let interval = UInt64(pingInterval) * 1_000_000_000
        heartbeat = Task { [weak self, weak socket] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: interval)
                    guard let self, let socket, self.signal === socket else { return }
                    guard Date().timeIntervalSince(self.lastPong) <= Double(self.pingTimeout) else {
                        throw RoomError.timedOut
                    }
                    var ping = Livekit_Ping()
                    ping.timestamp = Int64(Date().timeIntervalSince1970 * 1000)
                    try await socket.send(.pingReq(ping))
                } catch {
                    if !Task.isCancelled, let socket { self?.transportFailed(error, socket: socket) }
                    return
                }
            }
        }
    }

    private func wait(until done: () -> Bool, session: UUID, timeout: TimeInterval = 15) async throws {
        let transport = media
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while true {
            try check(session)
            guard media === transport else { throw RoomError.disconnected }
            if let failure { throw failure }
            if done() { return }
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw RoomError.timedOut }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    private func sortParticipants() {
        participants.sort { ($0.joinedAt, $0.id) < ($1.joinedAt, $1.id) }
    }

    private func transportFailed(_ error: Error, socket: SignalConnection) {
        guard signal === socket else { return }
        failure = (error as? RoomError) ?? RoomError.unavailable
        if connectionState == .connected { startRecovery(forceRestart: false) }
    }

    private func startRecovery(forceRestart: Bool) {
        guard reconnectTask == nil, let endpoint = connectedURL else { return }
        let session = generation
        let restore = (microphoneEnabled, cameraEnabled, screenShareEnabled)
        connectionState = .reconnecting
        trackSettings.pause()
        readTask?.cancel()
        heartbeat?.cancel()
        signal?.close()
        signal = nil
        reconnectTask = Task { [weak self] in
            guard let self else { return }
            defer { if session == generation { reconnectTask = nil } }
            do {
                if !forceRestart && canResume {
                    do {
                        try await resume(at: endpoint, session: session)
                        try check(session)
                        connectionState = .connected
                        return
                    } catch let error as RoomError {
                        if case .rejected = error { throw error }
                        if case .permissionDenied = error { throw error }
                    } catch is CancellationError { throw CancellationError() }
                }
                for participant in participants {
                    for publication in participant.publications {
                        let id = publication.id
                        guard unsubscribed.contains(id) || trackSettings.desired[id] != nil else { continue }
                        let identity = RoomTrackIdentity(owner: participant.identity, source: publication.source, name: publication.name)
                        // An identity/source/name combination must identify exactly one publication.
                        guard participant.publications.filter({ $0.source == publication.source && $0.name == publication.name }).count == 1 else { continue }
                        restorePreferences[identity] = RoomTrackPreferences(unsubscribed: unsubscribed.contains(id), settings: trackSettings.desired[id])
                    }
                }
                unsubscribed = []
                trackSettings.reset()
                let order = [endpoint] + endpoints.filter { $0 != endpoint }
                for delay in [0, 300, 1200, 2700, 4800, 7000, 7000, 7000, 7000, 7000] {
                    try check(session)
                    if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000) }
                    do {
                        try await joinRanked(order, generation: session)
                    } catch let error as RoomError where error.permitsNextEndpoint { continue }
                    try check(session)
                    if let socket = signal { try await restoreSubscriptions(socket) }
                    if restore.0 { try await setMicrophoneEnabled(true) }
                    if restore.1 { try await setCameraEnabled(true) }
                    if restore.2 { try await setScreenShareEnabled(true) }
                    connectionState = .connected
                    return
                }
                throw RoomError.unavailable
            } catch {
                guard generation == session else { return }
                finish()
                if !(error is CancellationError) { lastError = error.localizedDescription }
            }
        }
    }

    private func resume(at endpoint: URL, session: UUID, initialTLS: [MediaICEServer]? = nil) async throws {
        guard let media, let sid = localParticipant?.id else { throw RoomError.disconnected }
        let reason: Livekit_ReconnectReason? = initialTLS == nil ? nil : (subscriberPrimary ? .rrSubscriberFailed : .rrPublisherFailed)
        if let initialTLS { try media.updateICEServers(initialTLS, forceRelay: true) }
        let socket = try SignalConnection(endpoint: endpoint, token: token, resumeSID: sid, reason: reason)
        signal = socket
        failure = nil
        let first = try await socket.open()
        try check(session)
        switch first.message {
        case let .leave(leave) where initialTLS != nil:
            if leave.canReconnect { throw RoomError.unavailable }
            throw RoomError.refused("The server ended this session (\(leave.reason)).")
        case .join, .leave: throw RoomError.invalidSignal
        case let .reconnect(reply):
            if !reply.iceServers.isEmpty {
                let advertised = Self.ice(reply.iceServers)
                let servers = initialTLS == nil ? advertised : MediaICEServer.tlsRelays(advertised)
                guard !servers.isEmpty else { throw RoomError.unavailable }
                try media.updateICEServers(servers, forceRelay: initialTLS != nil)
            }
        default:
            try await handle(first, socket: socket)
        }
        if !lastAnswer.isEmpty {
            var sync = Livekit_SyncState()
            sync.offer = Self.sdp("offer", lastOffer)
            sync.answer = Self.sdp("answer", lastAnswer)
            sync.publishTracks = Array(published.values)
            sync.subscription = Livekit_UpdateSubscription.with {
                $0.trackSids = Array(unsubscribed)
                $0.subscribe = false
            }
            sync.dataChannels = media.dataChannels.compactMap { channel in
                guard channel.id >= 0 else { return nil }
                return Livekit_DataChannelInfo.with {
                    $0.label = channel.label
                    $0.id = UInt32(channel.id)
                    $0.target = channel.publisher ? .publisher : .subscriber
                }
            }
            try await socket.send(.syncState(sync))
        }
        startReader(socket)
        startHeartbeat(socket)
        if publisherNegotiated {
            outstandingOffer = false
            try await negotiate(iceRestart: true)
            try await wait(until: { !self.outstandingOffer }, session: session)
        }
        try await wait(until: { self.primaryState == .connected || (initialTLS != nil && self.primaryState == .failed) }, session: session)
        guard primaryState == .connected else { throw RoomError.unavailable }
        useTrackSettingsSocket(socket)
        try await trackSettings.flushAll()
    }

    private static func sdp(_ type: String, _ value: String) -> Livekit_SessionDescription {
        .with { $0.type = type; $0.sdp = value }
    }

    private func negotiate(iceRestart: Bool = false) async throws {
        guard let media, let socket = signal else { throw RoomError.disconnected }
        let session = generation
        try await wait(until: { !self.outstandingOffer }, session: session)
        outstandingOffer = true
        do {
            let offer = try await media.publisherOffer(iceRestart: iceRestart)
            try check(session)
            guard self.media === media, signal === socket else { throw RoomError.disconnected }
            try await socket.send(.offer(Self.sdp("offer", offer)))
            publisherNegotiated = true
        } catch {
            if signal === socket { outstandingOffer = false }
            throw error
        }
    }

    private func handle(_ response: Livekit_SignalResponse, socket: SignalConnection) async throws {
        guard let media, signal === socket else { return }
        switch response.message {
        case let .offer(offer):
            let answer = try await media.answerSubscriber(offer: offer.sdp)
            guard signal === socket else { return }
            lastOffer = offer.sdp
            lastAnswer = answer
            try await socket.send(.answer(Self.sdp("answer", answer)))
        case let .answer(answer):
            try await media.applyPublisher(answer: answer.sdp)
            if signal === socket { outstandingOffer = false }
        case let .trickle(candidate):
            try await media.addCandidate(candidate.candidateInit, publisher: candidate.target == .publisher)
        case let .update(update):
            for info in update.participants { updateParticipant(info) }
            sortParticipants()
            media.refreshReceivers()
            try await restoreSubscriptions(socket)
        case let .trackPublished(ack):
            if pendingCIDs.contains(ack.cid) { acknowledgements[ack.cid] = ack }
        case let .trackUnpublished(event):
            removeLocalPublication(event.trackSid)
        case let .mute(event):
            if let track = nativeTracks[event.sid] {
                try await media.setCaptureEnabled(!event.muted, track: track)
                if signal === socket { applyMuteState(event.sid, muted: event.muted) }
            }
        case let .subscribedQualityUpdate(update):
            if dynacast, let track = nativeTracks[update.trackSid] {
                let codec = update.subscribedCodecs.first {
                    $0.codec.caseInsensitiveCompare(videoOptions.codec.rawValue) == .orderedSame
                }
                let qualities = codec?.qualities ?? update.subscribedQualities
                if !qualities.isEmpty { media.setPublishingQualities(qualities, track: track) }
            }
        case let .refreshToken(value):
            if !value.isEmpty { token = value }
        case .pong, .pongResp:
            lastPong = Date()
        case let .roomUpdate(update):
            name = update.room.name
            metadata = update.room.metadata
        case let .speakersChanged(update):
            speakers(update.speakers, incremental: true)
        case let .connectionQuality(update):
            for item in update.updates {
                let quality: RoomConnectionQuality
                switch item.quality {
                case .excellent: quality = .excellent
                case .good: quality = .good
                case .poor: quality = .poor
                default: quality = .unknown
                }
                changeParticipant(item.participantSid) { $0.connectionQuality = quality }
            }
        case let .leave(leave):
            if leave.canReconnect, connectionState == .connected { startRecovery(forceRestart: true) }
            else if leave.canReconnect { throw RoomError.unavailable }
            else {
                finish()
                lastError = "The server ended this session (\(leave.reason))."
            }
        default: break
        }
    }

    private func changeParticipant(_ sid: String, _ change: (inout RoomParticipant) -> Void) {
        if var local = localParticipant, local.id == sid {
            change(&local)
            localParticipant = local
        } else if let index = participants.firstIndex(where: { $0.id == sid }) {
            change(&participants[index])
        }
    }

    private func speakers(_ items: [Livekit_SpeakerInfo], incremental: Bool) {
        if !incremental {
            localParticipant?.isSpeaking = false
            for index in participants.indices { participants[index].isSpeaking = false }
        }
        for item in items { changeParticipant(item.sid) { $0.isSpeaking = incremental ? item.active : true } }
    }

    private func updateParticipant(_ info: Livekit_ParticipantInfo) {
        if info.sid == localParticipant?.id {
            guard info.version >= (localInfo?.version ?? 0) else { return }
            localInfo = info
            updateLocalSnapshot()
            return
        }
        let previous = participants.first { $0.id == info.sid }
        guard info.version >= (previous?.version ?? 0) else { return }
        let removed = participants.filter { $0.id == info.sid || ($0.identity == info.identity && info.state != .disconnected) }
        participants.removeAll { item in removed.contains(where: { $0.id == item.id }) }
        let updated = RoomParticipant(info, previous: previous)
        if info.state != .disconnected { participants.append(updated) }
        let liveIDs = info.state == .disconnected ? Set<String>() : Set(info.tracks.map(\.sid))
        for publication in removed.flatMap(\.publications) where !liveIDs.contains(publication.id) {
            nativeTracks.removeValue(forKey: publication.id)
            trackSettings.remove(publication.id)
            unsubscribed.remove(publication.id)
            clearCryptorWarning(publication.id)
            unprotectedPublications.remove(publication.id)
        }
        for track in updated.publications {
            if track.muted {
                warnings.removeValue(forKey: track.id)
                unprotectedPublications.remove(track.id)
            }
            refreshMicrophoneWarning(track)
        }
        refreshEncryptionWarning()
    }

    private func updateLocalSnapshot() {
        guard var info = localInfo else { return }
        for ack in published.values where !info.tracks.contains(where: { $0.sid == ack.track.sid }) {
            info.tracks.append(ack.track)
        }
        localParticipant = RoomParticipant(info, previous: localParticipant)
    }

    private func receivedData(_ bytes: Data) {
        guard let packet = try? Livekit_DataPacket(serializedBytes: bytes) else { return }
        switch packet.value {
        case let .user(user):
            let sender = participants.first { $0.id == user.participantSid }
            let message = RoomDataMessage(data: user.payload, sender: sender, topic: user.hasTopic ? user.topic : nil,
                                          reliable: packet.kind == .reliable)
            dataSubject.send(message)
            onData?(message)
        case let .speaker(active): speakers(active.speakers, incremental: false)
        default: break
        }
    }

    public func send(data: Data, topic: String, reliable: Bool = true) async throws {
        guard let local = localParticipant, let media else { throw RoomError.disconnected }
        guard local.canPublishData else { throw RoomError.permissionDenied }
        if !publisherNegotiated && !outstandingOffer { try await negotiate() }
        try await wait(until: { media.isDataOpen(reliable: reliable) }, session: generation)
        let packet = Livekit_DataPacket.with {
            $0.kind = reliable ? .reliable : .lossy
            $0.user = Livekit_UserPacket.with {
                $0.participantSid = local.id
                $0.topic = topic
                $0.payload = data
            }
        }
        try media.send(packet.serializedData(), reliable: reliable)
    }

    private func restoreSubscriptions(_ socket: SignalConnection) async throws {
        guard !restorePreferences.isEmpty else { return }
        for participant in participants {
            for publication in participant.publications {
                let identity = RoomTrackIdentity(owner: participant.identity, source: publication.source, name: publication.name)
                guard let preference = restorePreferences[identity],
                      participant.publications.filter({ $0.source == identity.source && $0.name == identity.name }).count == 1
                else { continue }
                guard signal === socket else { return }
                if preference.unsubscribed {
                    try await socket.send(.subscription(.with { $0.trackSids = [publication.id]; $0.subscribe = false }))
                    guard signal === socket else { return }
                    unsubscribed.insert(publication.id)
                }
                if var setting = preference.settings, trackSettings.desired[publication.id] == nil {
                    setting.trackSids = [publication.id]
                    try await trackSettings.record(setting, for: publication.id)?.value
                    guard signal === socket else { return }
                }
                restorePreferences.removeValue(forKey: identity)
            }
        }
    }

    /// Release a local publication and its capture resources. Microphone and camera toggles preserve its SID.
    public func unpublish(_ source: RoomTrackSource) async throws {
        guard let media, let ack = published[source] else { return }
        guard pendingSources.insert(source).inserted else { throw RoomError.publicationInProgress }
        defer { if self.media === media { pendingSources.remove(source) } }
        removeLocalPublication(ack.track.sid)
        try await negotiate()
    }

    public func setSubscribed(_ subscribed: Bool, publicationID: String) async throws {
        guard let signal else { throw RoomError.disconnected }
        try await signal.send(.subscription(.with { $0.trackSids = [publicationID]; $0.subscribe = subscribed }))
        if subscribed { unsubscribed.remove(publicationID) } else { unsubscribed.insert(publicationID) }
    }

    private func useTrackSettingsSocket(_ socket: SignalConnection) {
        trackSettings.activate { [weak self] update in
            do { try await socket.send(.trackSetting(update)) }
            catch {
                if let self, self.signal === socket, self.connectionState == .connected, !Task.isCancelled {
                    self.lastError = error.localizedDescription
                }
                throw error
            }
        }
    }

    public func setTrackSettings(for publicationID: String, visible: Bool, width: Int, height: Int) async throws {
        guard signal != nil || connectionState == .reconnecting else { throw RoomError.disconnected }
        let update = Livekit_UpdateTrackSettings.with {
            $0.trackSids = [publicationID]
            $0.disabled = !visible
            $0.width = UInt32(clamping: width)
            $0.height = UInt32(clamping: height)
        }
        try await trackSettings.record(update, for: publicationID)?.value
    }

    /// Supply .zero for a mounted hidden view and nil when removing that view.
    func updateViewport(id: UUID, publicationID: String, size: CGSize?) {
        guard size == nil || participants.contains(where: { member in
            member.publications.contains { $0.id == publicationID && $0.type == .video }
        }) else { return }
        trackSettings.updateViewport(id: id, publicationID: publicationID, size: size)
    }

    public func videoTrack(for publicationID: String) -> LKRTCVideoTrack? {
        nativeTracks[publicationID] as? LKRTCVideoTrack
    }

    public func switchCamera() async throws {
        guard let media else { throw RoomError.disconnected }
        try await media.switchCamera()
    }

    public func setMicrophoneEnabled(_ enabled: Bool) async throws { try await setSource(.microphone, enabled: enabled) }
    public func setCameraEnabled(_ enabled: Bool) async throws { try await setSource(.camera, enabled: enabled) }
    /// Transfer a running preview's capture session to a newly published camera.
    public func setCameraEnabled(_ enabled: Bool, startingWith preview: RTCCameraPreview) async throws {
        guard enabled else { try await setCameraEnabled(false); return }
        guard let media, let local = localParticipant else { throw RoomError.disconnected }
        guard local.canPublish, local.allowedSources.isEmpty || local.allowedSources.contains(.camera) else {
            throw RoomError.permissionDenied
        }
        guard published[.camera] == nil, !pendingSources.contains(.camera) else { throw RoomError.publicationInProgress }
        guard !requireEncryption || key != nil else { throw RoomError.invalidKey }
        let track = preview.track
        try media.adoptCameraPreview(preview)
        do { try await setCameraEnabled(true) }
        catch {
            if let track { media.unpublish(track) }
            throw error
        }
    }
    public func setScreenShareEnabled(_ enabled: Bool) async throws { try await setSource(.screenShare, enabled: enabled) }

    private func setSource(_ source: RoomTrackSource, enabled: Bool) async throws {
        guard let media, let socket = signal, let local = localParticipant else { throw RoomError.disconnected }
        guard pendingSources.insert(source).inserted else { throw RoomError.publicationInProgress }
        defer { if self.media === media { pendingSources.remove(source) } }
        if enabled {
            guard local.canPublish, local.allowedSources.isEmpty || local.allowedSources.contains(source) else {
                throw RoomError.permissionDenied
            }
        }
        if let ack = published[source], let track = nativeTracks[ack.track.sid] {
            if source == .screenShare && !enabled {
                removeLocalPublication(ack.track.sid)
                try await negotiate()
            } else if ack.track.muted == enabled {
                try await media.setCaptureEnabled(enabled, track: track)
                guard self.media === media else { throw RoomError.disconnected }
                applyMuteState(ack.track.sid, muted: !enabled)
                try await socket.send(.mute(.with { $0.sid = ack.track.sid; $0.muted = !enabled }))
            }
            return
        }
        guard enabled else { return }
        guard !requireEncryption || key != nil else { throw RoomError.invalidKey }
        let session = generation
        let track: LKRTCMediaStreamTrack
        let sourceValue: Livekit_TrackSource
        switch source {
        case .microphone: track = try await media.prepareMic(); sourceValue = .microphone
        case .camera:
            if let cameraProvider { track = try await cameraProvider(media) }
            else { track = try await media.prepareCamera() }
            sourceValue = .camera
        case .screenShare: track = try await media.prepareScreen(); sourceValue = .screenShare
        default: throw RoomError.refused("Unsupported capture source.")
        }
        var installed = false
        defer {
            if self.media === media {
                pendingCIDs.remove(track.trackId)
                acknowledgements.removeValue(forKey: track.trackId)
            }
            if !installed { media.unpublish(track) }
        }
        try check(session)
        guard self.media === media else { throw RoomError.disconnected }
        var request = Livekit_AddTrackRequest()
        request.cid = track.trackId
        request.name = String(describing: source)
        request.source = sourceValue
        request.type = source == .microphone ? .audio : .video
        request.encryption = key == nil ? .none : .gcm
        request.disableRed = source == .microphone && key != nil
        if source != .microphone {
            request.layers = media.videoLayers(for: track, options: videoOptions)
            if let largest = request.layers.last {
                request.width = largest.width
                request.height = largest.height
            }
        }
        pendingCIDs.insert(track.trackId)
        try await socket.send(.addTrack(request))
        try await wait(until: { self.acknowledgements[track.trackId] != nil }, session: session)
        guard let ack = acknowledgements[track.trackId], !ack.track.sid.isEmpty else { throw RoomError.invalidSignal }
        try media.publish(track, options: videoOptions)
        try await negotiate()
        try check(session)
        guard self.media === media else { throw RoomError.disconnected }
        installed = true
        published[source] = ack
        nativeTracks[ack.track.sid] = track
        updateEnabled(source, enabled: true)
        updateLocalSnapshot()
    }

    private func applyMuteState(_ sid: String, muted: Bool) {
        guard let (source, _) = published.first(where: { $0.value.track.sid == sid }) else { return }
        nativeTracks[sid]?.isEnabled = !muted
        published[source]?.track.muted = muted
        if let index = localInfo?.tracks.firstIndex(where: { $0.sid == sid }) { localInfo?.tracks[index].muted = muted }
        updateEnabled(source, enabled: !muted)
        updateLocalSnapshot()
    }

    private func removeLocalPublication(_ sid: String, release: Bool = true) {
        guard let (source, _) = published.first(where: { $0.value.track.sid == sid }) else { return }
        if release, let track = nativeTracks[sid] { media?.unpublish(track) }
        nativeTracks.removeValue(forKey: sid)
        published.removeValue(forKey: source)
        localInfo?.tracks.removeAll { $0.sid == sid }
        updateEnabled(source, enabled: false)
        updateLocalSnapshot()
    }

    private func updateEnabled(_ source: RoomTrackSource, enabled: Bool) {
        switch source {
        case .microphone: microphoneEnabled = enabled
        case .camera: cameraEnabled = enabled
        case .screenShare: screenShareEnabled = enabled
        default: break
        }
    }
}

// View layout can change again while a WebSocket send is suspended on the main actor.
// Keep the latest intent and serialize sends for each publication on the active socket.
@MainActor
final class RoomTrackSettings {
    private(set) var desired: [String: Livekit_UpdateTrackSettings] = [:]
    private var sent: [String: Livekit_UpdateTrackSettings] = [:]
    private var writes: [String: Task<Void, Error>] = [:]
    private var send: ((Livekit_UpdateTrackSettings) async throws -> Void)?
    private var viewports: [String: [UUID: CGSize]] = [:]

    func activate(_ send: @escaping (Livekit_UpdateTrackSettings) async throws -> Void) {
        pause()
        self.send = send
    }

    func pause() {
        for task in writes.values { task.cancel() }
        writes.removeAll()
        sent.removeAll()
        send = nil
    }

    func reset() {
        pause()
        desired.removeAll()
        viewports.removeAll()
    }

    func remove(_ id: String) {
        writes.removeValue(forKey: id)?.cancel()
        desired.removeValue(forKey: id)
        sent.removeValue(forKey: id)
        viewports.removeValue(forKey: id)
    }

    func updateViewport(id: UUID, publicationID: String, size: CGSize?) {
        if let size {
            let visible = size.width.isFinite && size.height.isFinite && size.width > 0 && size.height > 0
            viewports[publicationID, default: [:]][id] = visible ? size : .zero
        } else {
            guard viewports[publicationID]?.removeValue(forKey: id) != nil else { return }
            if viewports[publicationID]?.isEmpty == true { viewports.removeValue(forKey: publicationID) }
        }
        // Select an actual renderer. Independent maxima could combine a portrait
        // tile's height with a different landscape tile's width.
        let largest = viewports[publicationID]?.values.max { a, b in
            let aSize = a.width + a.height, bSize = b.width + b.height
            return aSize == bSize ? a.width < b.width : aSize < bSize
        } ?? .zero
        let update = Livekit_UpdateTrackSettings.with {
            $0.trackSids = [publicationID]
            $0.disabled = largest == .zero
            $0.width = UInt32(min(largest.width.rounded(.up), CGFloat(UInt32.max)))
            $0.height = UInt32(min(largest.height.rounded(.up), CGFloat(UInt32.max)))
        }
        record(update, for: publicationID)
    }

    @discardableResult
    func record(_ update: Livekit_UpdateTrackSettings, for id: String) -> Task<Void, Error>? {
        desired[id] = update
        return schedule(id)
    }

    func flushAll() async throws {
        let pending = desired.keys.compactMap { schedule($0) }
        for task in pending { try await task.value }
    }

    private func schedule(_ id: String) -> Task<Void, Error>? {
        if let running = writes[id] { return running }
        guard let send, desired[id] != sent[id] else { return nil }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            // Cancelling a write removes it from the table immediately. Its old
            // completion must never clear a replacement task or populate a new socket's cache.
            defer { if !Task.isCancelled { writes.removeValue(forKey: id) } }
            while !Task.isCancelled, let update = desired[id], update != sent[id] {
                try await send(update)
                try Task.checkCancellation()
                sent[id] = update
            }
        }
        writes[id] = task
        return task
    }
}
