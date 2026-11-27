import XCTest
@testable import Rooms

final class InviteTests: XCTestCase {
    func testSignedQRPreservesRoomAndHost() throws {
        let invite = try RoomInvite("https://dtelecom-live.vercel.app/prejoin?room=Music+%26+TV#host=a%2Bb%3D")
        XCTAssertEqual(invite.room, "Music & TV")
        let request = try invite.joinRequest(name: " Alice ")
        XCTAssertEqual(request.url?.absoluteString, "https://dtelecom-live.vercel.app/api/join")
        let body = try XCTUnwrap(request.httpBody)
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: body),
                       ["room": "Music & TV", "identity": "Alice", "hostKey": "a+b="])
    }

    func testRejectsUnconfiguredOriginAndInvalidRoles() throws {
        for link in ["https://dtelecom-live.vercel.app.evil.invalid/prejoin?room=r",
                     "https://x@dtelecom-meet.vercel.app/prejoin?room=r",
                     "https://dtelecom-live.vercel.app:3000/prejoin?room=r",
                     "https://dtelecom-live.vercel.app/prejoin?room=+"] {
            XCTAssertThrowsError(try RoomInvite(link))
        }
        let invite = try RoomInvite("https://dtelecom-live.vercel.app/prejoin?room=r#host=signed")
        func response(_ role: String, _ url: String = "wss://node.invalid") -> Data {
            Data("{\"role\":\"\(role)\",\"token\":\"test\",\"wsUrl\":\"\(url)\"}".utf8)
        }
        XCTAssertEqual(try invite.readAdmission(response("host")).role, .host)
        XCTAssertThrowsError(try invite.readAdmission(response("guest")))
        XCTAssertThrowsError(try invite.readAdmission(response("viewer")))
        XCTAssertThrowsError(try invite.readAdmission(response("host", "ws://node.invalid")))
    }

    func testPrimaryOnlyAndRankedViewerAdmission() throws {
        let invite = try RoomInvite("https://dtelecom-live.vercel.app/prejoin?room=abc")
        let primary = Data(#"{"role":"viewer","token":"test","wsUrl":"wss://a.invalid"}"#.utf8)
        XCTAssertNil(try invite.readAdmission(primary).fallbackUrls)
        let ranked = Data(#"{"role":"viewer","token":"test","wsUrl":"wss://a.invalid","fallbackUrls":["wss://a.invalid","wss://b.invalid"]}"#.utf8)
        XCTAssertEqual(try invite.readAdmission(ranked).fallbackUrls?.map(\.absoluteString), ["wss://a.invalid","wss://b.invalid"])
    }

    func testRoomChatWireFormat() throws {
        let data = try JSONEncoder().encode(ChatMessage("Καλημέρα 👋"))
        XCTAssertEqual(ChatMessage.read(data, topic: "lk-chat-topic"), "Καλημέρα 👋")
        XCTAssertNil(ChatMessage.read(data, topic: "other"))
        let legacy = Data(#"{"message":"hello"}"#.utf8)
        XCTAssertEqual(ChatMessage.read(legacy, topic: "lk-chat-topic"), "hello")
    }
}
