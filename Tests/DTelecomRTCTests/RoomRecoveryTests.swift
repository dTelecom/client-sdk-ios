import Combine
import Foundation
import XCTest
@testable import DTelecomRTC

/// Opt-in integration with an issuer, browser peer and a loopback signaling relay.
final class RoomRecoveryTests: XCTestCase {
    private struct Grant: Decodable {
        let token: String
        let primary: URL
        let proxy: URL
        let alternate: URL
        let browserName: String
        let key: String?
    }

    private struct BrowserSample: Decodable {
        let frames: Int
        let dark: Int
        let light: Int
        let audioWindows: Int
        let errors: Int
    }

    private func request(_ endpoint: URL, _ path: String, post: Bool = false, body: Data? = nil) async throws -> Data {
        var request = URLRequest(url: endpoint.appendingPathComponent(path))
        request.httpMethod = post ? "POST" : "GET"
        request.httpBody = body
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    @MainActor
    func testRankedJoinResumeAndFullRestart() async throws {
        guard let config = ProcessInfo.processInfo.environment["DTELECOM_RECOVERY_ENDPOINT"], let endpoint = URL(string: config)
        else { throw XCTSkip("Set DTELECOM_RECOVERY_ENDPOINT for ranked-node integration.") }
        let grant = try JSONDecoder().decode(Grant.self, from: try await request(endpoint, "grant"))
        let room = Room()
        room.videoOptions = .init(simulcast: false)
        let camera = PatternCamera(), tone = Tone()
        room.cameraProvider = { camera.start($0) }
        if let key = grant.key { try room.setEncryptionKey(key) }
        var transitions = [String](), replies = Set<String>(), results = [[String: Any]]()
        let subscription = room.$connectionState.sink { transitions.append(String(describing: $0)) }
        room.onData = { event in
            guard event.reliable, event.topic == "lk-chat-topic", event.sender?.identity == grant.browserName,
                  let object = try? JSONSerialization.jsonObject(with: event.data) as? [String: Any],
                  let message = object["message"] as? String else { return }
            replies.insert(message)
        }
        func assertCondition(_ value: Bool, _ description: String) throws {
            if !value { throw NSError(domain: "RoomRecovery", code: 1, userInfo: [NSLocalizedDescriptionKey: description]) }
        }
        func checkMedia(_ stage: String) async throws {
            let phrase = stage + UUID().uuidString
            let body = try JSONSerialization.data(withJSONObject: ["message": phrase, "timestamp": Int(Date().timeIntervalSince1970 * 1000), "type": "text"])
            try await room.send(data: body, topic: "lk-chat-topic")
            let media = try XCTUnwrap(room.media)
            func counters() async -> (Double, Double) {
                let stats = await media.statistics()
                var video = 0.0, audio = 0.0
                for entry in stats.subscriber.statistics.values where entry.type == "inbound-rtp" {
                    video += (entry.values["framesDecoded"] as? NSNumber)?.doubleValue ?? 0
                    audio += (entry.values["totalAudioEnergy"] as? NSNumber)?.doubleValue ?? 0
                }
                return (video, audio)
            }
            let start = await counters()
            let first = try JSONDecoder().decode(BrowserSample.self, from: try await request(endpoint, "status"))
            var values = [String: Any](), success = false
            for _ in 0..<60 {
                let end = await counters()
                let peer = try JSONDecoder().decode(BrowserSample.self, from: try await request(endpoint, "status"))
                let chat = replies.contains("ack " + phrase)
                success = end.0-start.0 >= 3 && end.1-start.1 > 0 && peer.frames-first.frames >= 3 &&
                    peer.dark > first.dark && peer.light > first.light && peer.audioWindows-first.audioWindows >= 2 && chat
                values = ["stage": stage, "nativeDecodedFrames": Int(end.0-start.0), "nativeAudioEnergy": end.1-start.1,
                          "browserFrames": peer.frames-first.frames, "browserDarkFrames": peer.dark-first.dark,
                          "browserLightFrames": peer.light-first.light, "browserToneWindows": peer.audioWindows-first.audioWindows,
                          "browserEncryptionWarnings": peer.errors, "chatAcknowledged": chat,
                          "cameraEnabled": room.cameraEnabled, "microphoneEnabled": room.microphoneEnabled]
                if success { break }
                try await Task.sleep(nanoseconds: 350_000_000)
            }
            results.append(values)
            try assertCondition(success, "\(stage) did not exchange fresh media and reliable chat")
        }
        func recover(_ stage: String, desired: URL) async throws {
            let start = transitions.count
            _ = try await request(endpoint, stage, post: true)
            for _ in 0..<320 {
                if transitions.dropFirst(start).contains("reconnecting"), room.connectionState == .connected,
                   room.connectedURL == desired { return }
                if room.connectionState == .disconnected { throw RoomError.refused(room.lastError ?? "Disconnected during " + stage) }
                try await Task.sleep(nanoseconds: 125_000_000)
            }
            throw RoomError.refused(stage + " did not complete")
        }
        var capturedError: Error?
        do {
            try await room.connect(url: grant.primary, token: grant.token, fallbackURLs: [grant.proxy,grant.alternate])
            try assertCondition(room.connectedURL == grant.proxy, "Initial join did not advance to the next ranked endpoint")
            let sid = room.localParticipant?.id
            MicrophoneProcessing.shared.setProcessor(tone)
            try await room.setMicrophoneEnabled(true)
            try await room.setCameraEnabled(true)
            try await checkMedia("initial")
            try await recover("resume", desired: grant.proxy)
            try assertCondition(room.localParticipant?.id == sid, "Resume changed the participant SID")
            try await checkMedia("resume")
            try await recover("restart", desired: grant.alternate)
            try await checkMedia("restart")
        } catch { capturedError = error }
        let receipt: [String: Any] = ["success": capturedError == nil, "transitions": transitions, "stages": results,
                                     "issue": capturedError?.localizedDescription ?? ""]
        subscription.cancel()
        camera.stop()
        MicrophoneProcessing.shared.setProcessor(nil)
        await room.disconnect()
        _ = try await request(endpoint, "result", post: true, body: JSONSerialization.data(withJSONObject: receipt))
        if let capturedError { throw capturedError }
    }
}
