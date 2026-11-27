import XCTest
@testable import DTelecomRTC

final class RoomUIStateTests: XCTestCase {
    func testPagePrioritiesKeepExistingTileSlotsWithinPage() {
        func tile(_ id: String, speaking: Bool = false) -> RoomVideoTile {
            var info = Livekit_ParticipantInfo()
            info.identity = id
            info.sid = id
            var member = RoomParticipant(info)
            member.isSpeaking = speaking
            return RoomVideoTile(participant: member, publication: nil, source: .camera)
        }
        var order = RoomTileOrder()
        let initial = order.update([tile("a"), tile("b"), tile("c"), tile("d")], pageSize: 2)
        XCTAssertEqual(initial.map(\.participant.id), ["a", "b", "c", "d"])
        let updated = order.update([tile("a"), tile("b"), tile("c", speaking: true), tile("d")], pageSize: 2)
        XCTAssertEqual(updated.map(\.participant.id), ["a", "c", "b", "d"])
        let resized = order.update([tile("a"), tile("b"), tile("c", speaking: true), tile("d")], pageSize: 3)
        XCTAssertEqual(resized.map(\.participant.id), ["c", "a", "b", "d"])
    }
}

extension RoomUIStateTests {
    @MainActor func testViewportUsesOneVisibleRendererAndUnregistersOnlyItsOwner() {
        let settings = RoomTrackSettings()
        let portrait = UUID(), landscape = UUID(), sid = "TR_video"
        settings.updateViewport(id: portrait, publicationID: sid, size: CGSize(width: 200, height: 800))
        settings.updateViewport(id: landscape, publicationID: sid, size: CGSize(width: 650, height: 300))
        XCTAssertEqual(settings.desired[sid]?.width, 200)
        XCTAssertEqual(settings.desired[sid]?.height, 800)

        settings.updateViewport(id: portrait, publicationID: sid, size: .zero)
        XCTAssertEqual(settings.desired[sid]?.width, 650)
        XCTAssertFalse(settings.desired[sid]!.disabled)
        settings.updateViewport(id: portrait, publicationID: sid, size: nil)
        XCTAssertFalse(settings.desired[sid]!.disabled)
        settings.updateViewport(id: landscape, publicationID: sid, size: nil)
        XCTAssertTrue(settings.desired[sid]!.disabled)

        settings.remove(sid)
        settings.updateViewport(id: landscape, publicationID: sid, size: nil)
        XCTAssertNil(settings.desired[sid])
    }

    @MainActor func testVisibleHiddenVisibleWhileASettingsWriteIsInFlight() async throws {
        let settings = RoomTrackSettings(), tile = UUID(), sid = "TR_video"
        let visible = CGSize(width: 640, height: 360)
        let entered = expectation(description: "hidden update is in flight")
        var release: CheckedContinuation<Void, Never>?
        var wire: [Bool] = []
        settings.activate { update in
            wire.append(update.disabled)
            if update.disabled {
                await withCheckedContinuation { release = $0; entered.fulfill() }
            }
        }
        settings.updateViewport(id: tile, publicationID: sid, size: visible)
        try await settings.flushAll()
        settings.updateViewport(id: tile, publicationID: sid, size: .zero)
        await fulfillment(of: [entered], timeout: 2)
        settings.updateViewport(id: tile, publicationID: sid, size: visible)
        release?.resume()
        try await settings.flushAll()
        settings.updateViewport(id: tile, publicationID: sid, size: visible)
        try await settings.flushAll()
        XCTAssertEqual(wire, [false, true, false])
    }

    @MainActor func testResumeReplaysCurrentViewportAndIgnoresClosedSocketCompletion() async throws {
        let settings = RoomTrackSettings(), tile = UUID(), sid = "TR_video"
        let entered = expectation(description: "old socket is sending")
        var release: CheckedContinuation<Void, Never>?
        settings.activate { _ in await withCheckedContinuation { release = $0; entered.fulfill() } }
        let pending = settings.record(.with { $0.trackSids = [sid]; $0.width = 640; $0.height = 360 }, for: sid)
        await fulfillment(of: [entered], timeout: 2)
        settings.pause()
        settings.updateViewport(id: tile, publicationID: sid, size: .zero)

        var sent: [Livekit_UpdateTrackSettings] = []
        settings.activate { sent.append($0) }
        try await settings.flushAll()
        release?.resume()
        _ = try? await pending?.value
        try await settings.flushAll()
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(sent[0].disabled)

        settings.reset()
        settings.updateViewport(id: tile, publicationID: sid, size: nil)
        XCTAssertNil(settings.desired[sid])
    }
}
