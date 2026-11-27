import Foundation
import LiveKitWebRTC
import XCTest
@testable import DTelecomRTC

final class NativeIntegrationTests: XCTestCase {
    @MainActor
    func testCallJournalAcknowledgesOnlyItsOldestEvent() {
        let key = "org.dtelecom.rtc.callActions.v1"
        let store = UserDefaults.standard
        let original = store.object(forKey: key)
        defer { if let original { store.set(original, forKey: key) } else { store.removeObject(forKey: key) } }
        store.set([["id": "one", "action": "answer"], ["id": "two", "action": "end"]], forKey: key)
        SystemCalls.acknowledge("two")
        XCTAssertEqual(SystemCalls.pendingActions.compactMap { $0["id"] as? String }, ["one", "two"])
        SystemCalls.acknowledge("one")
        SystemCalls.acknowledge("one")
        XCTAssertEqual(SystemCalls.pendingActions.compactMap { $0["id"] as? String }, ["two"])
        SystemCalls.acknowledge("two")
        XCTAssertTrue(SystemCalls.pendingActions.isEmpty)
    }

    @MainActor
    func testRemoteCancellationBeforeAnIncomingInvitation() async {
        let id = UUID()
        SystemCalls.reportRemoteEnd(id)
        do {
            try await SystemCalls.reportIncoming(id, handle: "Test", displayName: "Test", video: false)
            XCTFail("A previously cancelled invitation was accepted")
        } catch {
            XCTAssertNil(SystemCalls.currentCallID)
        }
    }

    func testCaptureProcessorReplacementPreservesFormatAndReleases() throws {
        final class Processor: NSObject, LKRTCAudioCustomProcessingDelegate {
            var events: [String] = []
            func audioProcessingInitialize(sampleRate: Int, channels: Int) {
                events.append("\(sampleRate)/\(channels)")
            }
            func audioProcessingProcess(audioBuffer: LKRTCAudioBuffer) {}
            func audioProcessingRelease() { events.append("release") }
        }
        let owner = MicrophoneProcessing()
        let adapter = try XCTUnwrap(owner.module.capturePostProcessingDelegate)
        let first = Processor(), second = Processor()
        // Establish the capture format before attaching the effect, as for a live track.
        adapter.audioProcessingInitialize(sampleRate: 48_000, channels: 1)
        owner.setProcessor(first)
        defer { owner.setProcessor(nil); adapter.audioProcessingRelease() }
        owner.setProcessor(second)
        XCTAssertEqual(first.events, ["48000/1", "release"])
        XCTAssertEqual(second.events, ["48000/1"])
        adapter.audioProcessingInitialize(sampleRate: 16_000, channels: 2)
        owner.setProcessor(nil)
        XCTAssertEqual(second.events, ["48000/1", "16000/2", "release"])
    }

    func testDecodesForkSpecificFieldsAndEmitsSameWireBytes() throws {
        // The fork assigns Room field 11 to its string key (length-delimited).
        let wire = Data([0x5a, 0x04, 0x72, 0x6f, 0x6f, 0x6d])
        let room = try Livekit_Room(serializedBytes: wire)
        XCTAssertEqual(room.key, "room")
        XCTAssertEqual(try room.serializedData(), wire)
        let info = try Livekit_ParticipantInfo(serializedBytes: [0x70, 0x01, 0x78, 0x2a] as [UInt8])
        XCTAssertTrue(info.relayed)
        XCTAssertEqual(info.rttMs, 42)
    }
}
