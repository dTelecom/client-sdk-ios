import AVFoundation
import CoreVideo
import LiveKitWebRTC
import XCTest
@testable import DTelecomRTC

/// Optional integration with a running browser peer. The fixture issues an ephemeral room grant.
final class RoomInteropTests: XCTestCase {
    private struct Grant: Decodable {
        let token: String
        let wsUrl: URL
        let fallbackUrls: [URL]?
        let browserName: String
        let key: String?
    }
    private struct PeerSample: Decodable {
        let decodedFrames: Int
        let darkFrames: Int
        let lightFrames: Int
        let toneMatches: Int
    }
    @MainActor
    func testInteroperableMediaAndChat() async throws {
        guard let input = ProcessInfo.processInfo.environment["DTELECOM_INTEROP_ENDPOINT"],
              let endpoint = URL(string: input) else { throw XCTSkip("Set DTELECOM_INTEROP_ENDPOINT to run with a browser peer.") }
        let grant = try JSONDecoder().decode(Grant.self, from: try await fetch(endpoint))
        let room = Room()
        let camera = PatternCamera()
        let tone = Tone()
        room.cameraProvider = { transport in camera.start(transport) }
        if let key = grant.key { try room.setEncryptionKey(key) }
        let message = UUID().uuidString
        var acknowledged = false
        room.onData = { event in
            guard event.reliable, event.sender?.identity == grant.browserName, event.topic == "lk-chat-topic",
                  let object = try? JSONSerialization.jsonObject(with: event.data) as? [String: Any],
                  object["message"] as? String == "ack " + message else { return }
            acknowledged = true
        }
        do {
            try await room.connect(url: grant.wsUrl, token: grant.token, fallbackURLs: grant.fallbackUrls ?? [])
            MicrophoneProcessing.shared.setProcessor(tone)
            try await room.setMicrophoneEnabled(true)
            try await room.setCameraEnabled(true)
            let payload = try JSONSerialization.data(withJSONObject: ["type": "text", "message": message, "timestamp": Int(Date().timeIntervalSince1970 * 1000)])
            try await room.send(data: payload, topic: "lk-chat-topic")
            let media = try XCTUnwrap(room.media)
            let deadline = Date().addingTimeInterval(40)
            var counters: [String: Double] = [:]
            var decodedVideo = false, decodedAudio = false, peerDecoded = false
            repeat {
                let report = await media.statistics()
                for s in report.subscriber.statistics.values where s.type == "inbound-rtp" {
                    for k in ["framesDecoded", "totalSamplesReceived", "concealedSamples", "totalAudioEnergy"] {
                        if let n = s.values[k] as? NSNumber {
                            counters[k] = n.doubleValue
                        }
                    }
                }
                decodedVideo = (counters["framesDecoded"] ?? 0) >= 5
                decodedAudio = (counters["totalSamplesReceived"] ?? 0) - (counters["concealedSamples"] ?? 0) >= 2400 && (counters["totalAudioEnergy"] ?? 0) > 0.001
                let peer = try JSONDecoder().decode(PeerSample.self, from: try await fetch(endpoint.appendingPathComponent("status")))
                peerDecoded = peer.decodedFrames >= 5 && peer.darkFrames >= 1 && peer.lightFrames >= 1 && peer.toneMatches >= 2
                if peerDecoded && decodedVideo && decodedAudio && acknowledged { break }
                try await Task.sleep(nanoseconds: 300_000_000)
            } while Date() < deadline
            var req = URLRequest(url: endpoint.appendingPathComponent("result"))
            req.httpMethod = "POST"
            req.httpBody = try JSONSerialization.data(withJSONObject: ["decodedVideo": decodedVideo, "decodedAudio": decodedAudio, "peerDecoded": peerDecoded, "chatAcknowledged": acknowledged, "subscriber": counters, "generatedFrames": camera.count])
            _ = try await URLSession.shared.data(for: req)
            XCTAssertTrue(decodedVideo, "The native subscriber should decode video")
            XCTAssertTrue(decodedAudio, "The native subscriber should decode a non-silent stream")
            XCTAssertTrue(peerDecoded, "The remote peer should recognize the published tone and changing video")
            XCTAssertTrue(acknowledged, "A browser peer should attribute and echo the chat message")
        } catch {
            camera.stop()
            MicrophoneProcessing.shared.setProcessor(nil)
            await room.disconnect()
            throw error
        }
        camera.stop()
        MicrophoneProcessing.shared.setProcessor(nil)
        await room.disconnect()
    }

    private func fetch(_ endpoint: URL) async throws -> Data {
        var req = URLRequest(url: endpoint)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return data
    }
}

/// A source attached through the ordinary track registration and WebRTC sender path.
@MainActor
final class PatternCamera {
    private var pump: Task<Void, Never>?
    private(set) var count = 0
    func start(_ media: MediaTransport) -> LKRTCVideoTrack {
        stop()
        let (source, track) = media.makeVideoSource(width: 320, height: 180)
        let capturer = LKRTCVideoCapturer(delegate: source)
        pump = Task { @MainActor in
            while !Task.isCancelled {
                var frame: CVPixelBuffer?
                let status = CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_32BGRA, nil, &frame)
                guard status == kCVReturnSuccess, let frame else { return }
                CVPixelBufferLockBaseAddress(frame, [])
                if let base = CVPixelBufferGetBaseAddress(frame) {
                    memset(base, (count / 3).isMultiple(of: 2) ? 42 : 210, CVPixelBufferGetBytesPerRow(frame) * CVPixelBufferGetHeight(frame))
                }
                CVPixelBufferUnlockBaseAddress(frame, [])
                source.capturer(capturer, didCapture: LKRTCVideoFrame(buffer: LKRTCCVPixelBuffer(pixelBuffer: frame),
                    rotation: ._0, timeStampNs: Int64(DispatchTime.now().uptimeNanoseconds)))
                count += 1
                try? await Task.sleep(nanoseconds: 70_000_000)
            }
        }
        return track
    }
    func stop() { pump?.cancel(); pump = nil }
}

final class Tone: NSObject, LKRTCAudioCustomProcessingDelegate {
    private var phase = 0.0
    private var step = 0.0
    func audioProcessingInitialize(sampleRate: Int, channels: Int) {
        step = 2 * .pi * 920 / Double(sampleRate)
        phase = 0
    }
    func audioProcessingProcess(audioBuffer: LKRTCAudioBuffer) {
        for i in 0..<audioBuffer.frames {
            let value = Float(6500 * sin(phase))
            phase = (phase + step).truncatingRemainder(dividingBy: 2 * .pi)
            for c in 0..<audioBuffer.channels { audioBuffer.rawBuffer(forChannel: c)[i] = value }
        }
    }
    func audioProcessingRelease() {}
}
