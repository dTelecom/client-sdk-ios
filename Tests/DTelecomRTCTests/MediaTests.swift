import CoreVideo
import LiveKitWebRTC
import XCTest
@testable import DTelecomRTC

final class MediaTests: XCTestCase {
    @MainActor
    func testMicrophoneWarningGraceIsIndependentAndCancelledOnTeardown() async throws {
        let muted = RemoteMicrophoneFailure(), removed = RemoteMicrophoneFailure(), sustained = RemoteMicrophoneFailure()
        var shown: [String] = []
        muted.refresh(muted: false) { shown.append("muted") }
        removed.refresh(muted: false) { shown.append("removed") }
        sustained.refresh(muted: false) { shown.append("sustained") }
        muted.refresh(muted: true) { XCTFail("A muted microphone must stay quiet") }
        removed.cancel()
        XCTAssertTrue(shown.isEmpty)
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertEqual(shown, ["sustained"])
        muted.refresh(muted: false) { shown.append("unmuted") }
        sustained.refresh(muted: false) { XCTFail("A sustained warning is emitted once") }
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertEqual(shown, ["sustained", "unmuted"])
    }

    func testEncryptedReceiverReservationAndSlotReuse() throws {
        let makeOffer: (String) -> String = { id in [
            "v=0", "a=sendrecv", "m=audio 9 UDP/TLS/RTP/SAVPF 111", "a=mid:1",
            "a=sendonly", "a=msid:PA_a|" + id + " stable-slot", ""
        ].joined(separator: "\r\n") }
        let first = try XCTUnwrap(MediaReservation.make(makeOffer("TR_old"), existing: [:]))
        XCTAssertTrue(first.sdp.contains("a=inactive\r\n"))
        XCTAssertEqual(first.pending["1"]?.publication, "PA_a|TR_old")
        XCTAssertNil(try MediaReservation.make(makeOffer("TR_old"), existing: first.pending))
        let changed = try XCTUnwrap(MediaReservation.make(makeOffer("TR_new"), existing: first.pending))
        XCTAssertEqual(changed.pending["1"]?.publication, "PA_a|TR_new")
        XCTAssertThrowsError(try MediaReservation.make(makeOffer("TR_old") + "m=video 9 UDP/TLS/RTP/SAVPF 96\r\na=mid:1", existing: [:]))
        XCTAssertThrowsError(try MediaReservation.make(makeOffer("TR_old") + "a=msid:PA_b|TR_other slot", existing: [:]))
    }

    func testSignaledLayersMatchNativeSenderEncodings() {
        let layers = MediaVideoLayer.layers(width: 1280, height: 720, screen: false, options: .init())
        XCTAssertEqual(layers.map { $0.encoding.rid }, ["q", "h", "f"])
        XCTAssertEqual(layers.map { $0.signal.width }, [320, 640, 1280])
        XCTAssertEqual(layers.map { $0.signal.quality }, [.low, .medium, .high])
        XCTAssertEqual(layers.map { $0.encoding.maxFramerate }, [30, 30, 30])
        let single = MediaVideoLayer.layers(width: 320, height: 240, screen: false, options: .init(simulcast: false))
        XCTAssertEqual(single.map { $0.signal.quality }, [.high])
    }

    @MainActor
    func testEncryptedVideoWithMatchingKeysAtJoin() async throws {
        try await exerciseEncryptedVideo(matching: true)
    }

    @MainActor
    func testEncryptedVideoWithDifferentKeysAtJoin() async throws {
        try await exerciseEncryptedVideo(matching: false)
    }

    @MainActor
    private func exerciseEncryptedVideo(matching: Bool) async throws {
        let key = "   shared-key=="
        let a = try MediaTransport(iceServers: [], localIdentity: "Мария Smith", encryptionKey: key)
        let b = try MediaTransport(iceServers: [], localIdentity: "subscriber", encryptionKey: matching ? key : "incorrect")
        defer { a.close(); b.close() }
        let sink = TestVideoSink()
        var receivedVideo: LKRTCVideoTrack?
        var iceError: Error?
        var decryptionWarning = false
        var publicationAnnounced = false
        var trackPending = false
        b.shouldActivateReceiver = { stream, track in
            guard UUID(uuidString: stream) != nil, track.kind == "video" else { return false }
            if !trackPending {
                XCTAssertFalse(track.isEnabled)
                trackPending = true
            }
            return publicationAnnounced
        }
        a.onCandidate = { publisher, json in
            guard publisher else { return }
            Task { @MainActor in do { try await b.addCandidate(json, publisher: false) } catch { iceError = error } }
        }
        b.onCandidate = { publisher, json in
            guard !publisher else { return }
            Task { @MainActor in do { try await a.addCandidate(json, publisher: true) } catch { iceError = error } }
        }
        b.onTrack = { _, track in
            guard let video = track as? LKRTCVideoTrack else { return }
            receivedVideo = video
            video.add(sink)
        }
        b.onEncryptionState = { _, state in
            if state != .ok { decryptionWarning = true }
        }
        let camera = a.makeVideoSource(width: 320, height: 240)
        let capturer = LKRTCVideoCapturer(delegate: camera.source)
        try a.publish(camera.track, options: .init(simulcast: false))
        let offer = try await a.publisherOffer()
        let answer = try await b.answerSubscriber(offer: offer)
        try await a.applyPublisher(answer: answer)
        for _ in 0..<100 where !trackPending { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(trackPending)
        XCTAssertNil(receivedVideo)
        publicationAnnounced = true
        b.refreshReceivers()
        defer { receivedVideo?.remove(sink) }
        func pixelBuffer(_ fill: Int32) throws -> CVPixelBuffer {
            var pixel: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA, nil, &pixel), kCVReturnSuccess)
            let buffer = try XCTUnwrap(pixel)
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
            memset(base, fill, CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer))
            return buffer
        }
        // Immutable buffers avoid overwriting a frame still being encoded.
        let colors = try [pixelBuffer(0x18), pixelBuffer(0xC8)]
        for i in 0..<160 {
            camera.source.capturer(capturer, didCapture: LKRTCVideoFrame(buffer: LKRTCCVPixelBuffer(pixelBuffer: colors[(i / 5) % 2]),
                rotation: ._0, timeStampNs: Int64(DispatchTime.now().uptimeNanoseconds)))
            try await Task.sleep(nanoseconds: 40_000_000)
            if let error = iceError { throw error }
        }
        let received = await b.statistics().subscriber.statistics.values.filter { $0.type == "inbound-rtp" }
        let packets = received.reduce(0) { $0 + (($1.values["packetsReceived"] as? NSNumber)?.intValue ?? 0) }
        XCTAssertEqual(receivedVideo?.isEnabled, true)
        XCTAssertGreaterThan(packets, 30, "Sustained RTP traffic must reach the receiver in both cases.")
        if matching {
            XCTAssertFalse(decryptionWarning)
            XCTAssertTrue(sink.observedPattern, "The decoder should reproduce the publisher's dark and light frames.")
        } else {
            XCTAssertTrue(decryptionWarning, "Active mismatched media should report a key warning.")
            XCTAssertEqual(sink.frameCount, 0, "The native cryptor should keep failed ciphertext away from the renderer.")
        }
        publicationAnnounced = false
        var removedID: String?
        b.onTrackRemoved = { removedID = $0 }
        b.refreshReceivers()
        XCTAssertEqual(receivedVideo?.isEnabled, false)
        XCTAssertEqual(removedID, receivedVideo?.trackId)
    }
}

private final class TestVideoSink: NSObject, LKRTCVideoRenderer {
    private let lock = NSLock()
    private var frames = 0
    private var dark = false
    private var light = false
    var observedPattern: Bool { lock.lock(); defer { lock.unlock() }; return dark && light }
    var frameCount: Int { lock.lock(); defer { lock.unlock() }; return frames }
    func setSize(_ size: CGSize) {}
    func renderFrame(_ frame: LKRTCVideoFrame?) {
        guard let frame else { return }
        let buffer = frame.buffer.toI420()
        let y = buffer.dataY[Int(buffer.strideY) * Int(buffer.height / 2) + Int(buffer.width / 2)]
        lock.lock()
        frames += 1
        dark = dark || y < 85
        light = light || y > 140
        lock.unlock()
    }
}
