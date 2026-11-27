import CoreImage
import Foundation
import DTelecomBroadcast
import Network
import XCTest
@testable import DTelecomRTC

final class BroadcastReceiverTests: XCTestCase {
    func testFramesCrossExtensionSocketAndReportEnd() async throws {
        // The application and its extension normally obtain this URL from their App Group.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dt-\(Int.random(in: 1...99999))")
        // This peer specifically uses Network.framework’s fixed-size UNIX address.
        // Longer App Group paths exercise the length-tagged socket transport below.
        let socket = file.path.utf8.count < 100 ? file : URL(fileURLWithPath: "/tmp/dt-\(UUID().uuidString)")
        let frame = expectation(description: "JPEG decoded from the extension stream")
        let ended = expectation(description: "Extension closed")
        let receiver = try BroadcastReceiver(socketURL: socket, onFrame: { pixel in
            XCTAssertEqual(CVPixelBufferGetWidth(pixel), 24)
            XCTAssertEqual(CVPixelBufferGetHeight(pixel), 16)
            frame.fulfill()
        }, onEnded: { ended.fulfill() })
        try await receiver.start()
        defer { receiver.stop() }
        let client = NWConnection(to: .unix(path: socket.path), using: .tcp)
        client.start(queue: DispatchQueue(label: "screen-share-test"))
        defer { client.cancel() }
        let image = CIImage(color: .green).cropped(to: CGRect(x: 0, y: 0, width: 24, height: 16))
        let jpeg = try XCTUnwrap(CIContext().jpegRepresentation(of: image, colorSpace: CGColorSpaceCreateDeviceRGB()))
        var n = UInt32(jpeg.count).bigEndian
        let header = withUnsafeBytes(of: &n) { Data($0) }
        client.send(content: header, completion: .contentProcessed { error in XCTAssertNil(error) })
        client.send(content: jpeg, completion: .contentProcessed { error in XCTAssertNil(error) })
        await fulfillment(of: [frame], timeout: 8)
        client.cancel()
        await fulfillment(of: [ended], timeout: 8)
    }
}

extension BroadcastReceiverTests {
    func testProtectedSocketPathLengthAndExclusiveOwnership() async throws {
        // The fixed-size Darwin structure holds 104 bytes; its length-tagged socket address allows 253.
        let root = URL(fileURLWithPath: "/tmp/dt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for count in [103, 104, 165, 253, 254] {
            let directory = root.appendingPathComponent(String(repeating: "a", count: count - root.path.utf8.count - 3))
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent("s")
            XCTAssertEqual(file.path.utf8.count, count)
            if count > 253 {
                XCTAssertThrowsError(try BroadcastReceiver(socketURL: file, onFrame: { _ in }, onEnded: { }))
                continue
            }
            let queue = DispatchQueue(label: "broadcast.socket.test")
            let received = expectation(description: "fragmented frame on \(count)-byte path")
            let ended = expectation(description: "EOF on \(count)-byte path")
            let receiver = try BroadcastReceiver(socketURL: file, onFrame: { pixel in
                XCTAssertEqual(CVPixelBufferGetWidth(pixel), 24)
                received.fulfill()
            }, onEnded: { ended.fulfill() })
            try await receiver.start()
            let competing = try BroadcastReceiver(socketURL: file, onFrame: { _ in }, onEnded: { })
            do { try await competing.start(); XCTFail("A live receiver already owns this socket.") }
            catch let error as POSIXError { XCTAssertEqual(error.code, .EAGAIN) }

            let image = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 24, height: 16))
            let jpeg = try XCTUnwrap(CIContext().jpegRepresentation(of: image, colorSpace: CGColorSpaceCreateDeviceRGB()))
            var n = UInt32(jpeg.count).bigEndian
            let header = withUnsafeBytes(of: &n) { Data($0) }
            let ready = expectation(description: "connected")
            let socket = try queue.sync {
                try BroadcastSocket.connect(to: file, queue: queue) { result in
                    if case let .failure(error) = result { XCTFail(error.localizedDescription) }
                    ready.fulfill()
                }
            }
            await fulfillment(of: [ready], timeout: 5)
            for part in [header.prefix(1), header.dropFirst(), jpeg.prefix(7), jpeg.dropFirst(7)] {
                try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                    queue.async {
                        socket.write(part) { error in
                            if let error { done.resume(throwing: error) } else { done.resume() }
                        }
                    }
                }
            }
            await fulfillment(of: [received], timeout: 5)
            queue.sync { socket.close() }
            await fulfillment(of: [ended], timeout: 5)
            receiver.stop()
            try await competing.start()
            competing.stop()
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
    }
}

extension BroadcastReceiverTests {
    func testStaleSocketRecoveryAndCancellationDuringPartialHeader() async throws {
        let root = URL(fileURLWithPath: "/tmp/dt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("s")
        let queue = DispatchQueue(label: "broadcast.cancellation.test")
        let unexpectedFrame = expectation(description: "incomplete header must not be decoded")
        unexpectedFrame.isInverted = true
        let receiver = try BroadcastReceiver(socketURL: url, onFrame: { _ in unexpectedFrame.fulfill() }, onEnded: { })
        let sentinel = Data("another group file".utf8)
        try sentinel.write(to: url)
        do { try await receiver.start(); XCTFail("A regular file at the socket path must survive.") }
        catch let error as POSIXError { XCTAssertEqual(error.code, .EEXIST) }
        XCTAssertEqual(try Data(contentsOf: url), sentinel)
        try FileManager.default.removeItem(at: url)

        // Model a host that died after binding, leaving the socket file behind.
        let stale = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(stale, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let len = url.path.utf8.count + 2
        address.sun_len = UInt8(len)
        withUnsafeMutableBytes(of: &address.sun_path) { dest in
            url.path.utf8CString.withUnsafeBytes { dest.copyBytes(from: $0) }
        }
        let bound = withUnsafePointer(to: &address) { start in
            start.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(stale, $0, socklen_t(len)) }
        }
        Darwin.close(stale)
        XCTAssertEqual(bound, 0)
        try await receiver.start()
        let ready = expectation(description: "short header sent")
        let peerClosed = expectation(description: "local receiver stop closes peer")
        let socket = try queue.sync {
            try BroadcastSocket.connect(to: url, queue: queue) { result in
                guard case let .success(peer) = result else { XCTFail("Connect failed"); return }
                peer.readExactly(1) { eof in XCTAssertNil(eof); peerClosed.fulfill() }
                peer.write(Data([0,0])) { error in XCTAssertNil(error); ready.fulfill() }
            }
        }
        await fulfillment(of: [ready], timeout: 5)
        receiver.stop()
        await fulfillment(of: [peerClosed], timeout: 5)
        queue.sync { socket.close() }
        await fulfillment(of: [unexpectedFrame], timeout: 0.05)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
}
