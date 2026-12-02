import Foundation
import SwiftProtobuf
import XCTest
@testable import DTelecomRTC

final class RoomProtocolTests: XCTestCase {
    func testRankedIssuerEndpoints() throws {
        let primary = try XCTUnwrap(URL(string: "https://A.example:443/"))
        let alternatives = ["wss://a.example", "ws://downgrade.example", "ftp://invalid.example",
                            "wss://b.example/", "https://b.example:443", "https://c.example/region/"]
        let result = try SignalEndpoints(primary: primary, alternatives: alternatives.compactMap(URL.init(string:)))
        XCTAssertEqual(result.ordered.map(\.absoluteString), ["wss://a.example", "wss://b.example", "wss://c.example/region"])
    }

    func testSingleEndpointAndTerminalFailures() throws {
        let url = try XCTUnwrap(URL(string: "ws://localhost:7880"))
        XCTAssertEqual(try SignalEndpoints(primary: url, alternatives: []).ordered, [url])
        XCTAssertFalse(RoomError.rejected(403).permitsNextEndpoint)
        XCTAssertFalse(RoomError.invalidSignal.permitsNextEndpoint)
        XCTAssertTrue(RoomError.unavailable.permitsNextEndpoint)
        XCTAssertThrowsError(try SignalEndpoints(primary: XCTUnwrap(URL(string: "ftp://example.org")), alternatives: []))
    }

    func testInitialTLSRetryUsesAdvertisedRelaysAndTheirCredentials() {
        let udpTLS = "turns:a.example:443?transport=UDP"
        let tlsA = "turns:a.example:443"
        let tlsB = "TURNS:b.example:443?transport=tcp"
        let mixed = [MediaICEServer(urls: ["stun:a.example", "turn:a.example", udpTLS, tlsA], username: "a", credential: "first"),
                     MediaICEServer(urls: [tlsB], username: "b", credential: "second")]
        let relays = MediaICEServer.tlsRelays(mixed, alreadyRelayOnly: true)
        XCTAssertEqual(relays.map(\.urls), [[tlsA], [tlsB]])
        XCTAssertEqual(relays.map(\.username), ["a", "b"])
        XCTAssertEqual(relays.map(\.credential), ["first", "second"])
        XCTAssertTrue(MediaICEServer.tlsRelays(relays, alreadyRelayOnly: true).isEmpty)
        XCTAssertEqual(MediaICEServer.tlsRelays(relays).map(\.urls), [[tlsA], [tlsB]])
        XCTAssertTrue(MediaICEServer.tlsRelays([.init(urls: [udpTLS, "turn:a.example"], username: "", credential: "")]).isEmpty)
    }

    func testBroadcastRoomDataWireFormat() throws {
        // A reliable UserPacket with participant_sid PA, payload 'hi', topic 't'.
        let encoded = Data([0x12, 0x0b, 0x0a, 0x02, 0x50, 0x41, 0x12, 0x02, 0x68, 0x69, 0x22, 0x01, 0x74])
        let packet = try Livekit_DataPacket(serializedBytes: encoded)
        XCTAssertEqual(packet.kind, .reliable)
        XCTAssertEqual(packet.user.participantSid, "PA")
        XCTAssertEqual(packet.user.topic, "t")
        XCTAssertEqual(packet.user.payload, Data("hi".utf8))
        XCTAssertTrue(packet.user.destinationSids.isEmpty)
        XCTAssertEqual(try packet.serializedData(), encoded)
    }
}

extension RoomProtocolTests {
    func testEncryptedReceiverRequiresMatchingParticipantPublicationAndMediaType() {
        func status(_ sid: String, _ kind: String, _ encryption: Livekit_Encryption.TypeEnum) -> RoomReceiverAdmission {
            var publisher = Livekit_ParticipantInfo()
            publisher.sid = "PA_owner"
            publisher.tracks = [.with { $0.sid = "TR_camera"; $0.type = .video; $0.encryption = encryption }]
            return .evaluate(streamID: sid, nativeID: "TR_camera", kind: kind, participants: [RoomParticipant(publisher)])
        }
        XCTAssertEqual(status("PA_other|TR_camera", "video", .gcm), .awaitingPublication)
        XCTAssertEqual(status("PA_owner|TR_previous", "video", .gcm), .awaitingPublication)
        XCTAssertEqual(status("PA_owner|TR_camera", "audio", .gcm), .awaitingPublication)
        XCTAssertEqual(status("PA_owner|TR_camera", "video", .none), .denied(publicationID: "TR_camera", muted: false))
        XCTAssertEqual(status("PA_owner|TR_camera", "video", .gcm), .allowed(publicationID: "TR_camera"))
        XCTAssertEqual(status("PA_owner", "video", .gcm), .allowed(publicationID: "TR_camera"))
    }
}
