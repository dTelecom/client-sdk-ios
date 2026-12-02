import Foundation
import SwiftProtobuf

public enum RoomError: Error, LocalizedError {
    case invalidEndpoint, unavailable, timedOut, disconnected, invalidSignal
    case rejected(Int), permissionDenied, publicationInProgress, invalidKey
    case refused(String)

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint: return "Invalid signaling endpoint."
        case .unavailable: return "The signaling endpoint could not be reached."
        case .timedOut: return "The room operation timed out."
        case .disconnected: return "The room is disconnected."
        case .invalidSignal: return "The server returned an unexpected signaling message."
        case let .rejected(status): return "Room admission failed (HTTP \(status))."
        case .permissionDenied: return "The room grant does not permit this operation."
        case .publicationInProgress: return "A change to this publication is already in progress."
        case .invalidKey: return "The room media key must be nonempty."
        case let .refused(reason): return reason
        }
    }

    var permitsNextEndpoint: Bool {
        switch self {
        case .unavailable, .timedOut: return true
        default: return false
        }
    }
}

struct SignalEndpoints {
    let ordered: [URL]

    init(primary: URL, alternatives: [URL]) throws {
        func normalize(_ url: URL) -> URL? {
            guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let raw = parts.scheme?.lowercased(), let host = parts.host, !host.isEmpty,
                  parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil
            else { return nil }
            switch raw {
            case "wss", "https": parts.scheme = "wss"
            case "ws", "http": parts.scheme = "ws"
            default: return nil
            }
            parts.host = host.lowercased()
            if (parts.scheme == "wss" && parts.port == 443) || (parts.scheme == "ws" && parts.port == 80) {
                parts.port = nil
            }
            while parts.path.hasSuffix("/") { parts.path.removeLast() }
            return parts.url
        }
        guard let first = normalize(primary) else { throw RoomError.invalidEndpoint }
        var seen: Set<URL> = [first]
        var urls = [first]
        for candidate in alternatives {
            guard let url = normalize(candidate), first.scheme != "wss" || url.scheme == "wss",
                  seen.insert(url).inserted else { continue }
            urls.append(url)
        }
        ordered = urls
    }
}

private final class SignalSessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Only the grant issuer selects the nodes which may receive the credential.
        completionHandler(nil)
    }
}

@MainActor
final class SignalConnection {
    let endpoint: URL
    private let session: URLSession
    private let socket: URLSessionWebSocketTask
    private let validation: URLRequest
    private var closed = false

    init(endpoint: URL, token: String, resumeSID: String? = nil, reason: Livekit_ReconnectReason? = nil) throws {
        self.endpoint = endpoint
        guard var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else { throw RoomError.invalidEndpoint }
        parts.path += "/rtc"
        parts.queryItems = [
            URLQueryItem(name: "sdk", value: "swift"), URLQueryItem(name: "protocol", value: "9"),
            URLQueryItem(name: "version", value: "1.0.1"), URLQueryItem(name: "os", value: "iOS"),
            URLQueryItem(name: "auto_subscribe", value: "1"), URLQueryItem(name: "adaptive_stream", value: "1")
        ]
        if let resumeSID {
            parts.queryItems?.append(URLQueryItem(name: "reconnect", value: "1"))
            parts.queryItems?.append(URLQueryItem(name: "sid", value: resumeSID))
            if let reason { parts.queryItems?.append(URLQueryItem(name: "reconnect_reason", value: String(reason.rawValue))) }
        }
        func authenticated(_ parts: URLComponents) throws -> URLRequest {
            guard let url = parts.url else { throw RoomError.invalidEndpoint }
            var request = URLRequest(url: url)
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            return request
        }
        let upgrade = try authenticated(parts)
        parts.scheme = parts.scheme == "wss" ? "https" : "http"
        parts.path += "/validate"
        validation = try authenticated(parts)
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 8
        session = URLSession(configuration: config, delegate: SignalSessionDelegate(), delegateQueue: nil)
        socket = session.webSocketTask(with: upgrade)
    }

    func open() async throws -> Livekit_SignalResponse {
        try Task.checkCancellation()
        socket.resume()
        let deadline = Task { @MainActor [socket] in
            try await Task.sleep(nanoseconds: 5_000_000_000)
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer { deadline.cancel() }
        do {
            return try await withTaskCancellationHandler {
                try await receive()
            } onCancel: { [socket] in socket.cancel(with: .goingAway, reason: nil) }
        } catch {
            deadline.cancel()
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            if error is SwiftProtobuf.BinaryDecodingError || error is SwiftProtobuf.JSONDecodingError { throw RoomError.invalidSignal }
            let status: Int
            if let response = socket.response as? HTTPURLResponse, (400..<500).contains(response.statusCode) {
                status = response.statusCode
            } else {
                do {
                    let (_, response) = try await session.data(for: validation)
                    guard let http = response as? HTTPURLResponse else { throw RoomError.unavailable }
                    status = http.statusCode
                } catch {
                    try Task.checkCancellation()
                    guard !closed else { throw CancellationError() }
                    throw RoomError.unavailable
                }
            }
            if status == 200 || status >= 500 { throw RoomError.unavailable }
            throw RoomError.rejected(status)
        }
    }

    func receive() async throws -> Livekit_SignalResponse {
        switch try await socket.receive() {
        case let .data(data): return try Livekit_SignalResponse(serializedBytes: data)
        case let .string(json): return try Livekit_SignalResponse(jsonString: json)
        @unknown default: throw RoomError.invalidSignal
        }
    }

    func send(_ value: Livekit_SignalRequest.OneOf_Message) async throws {
        guard !closed else { throw RoomError.disconnected }
        var request = Livekit_SignalRequest()
        request.message = value
        try await socket.send(.data(try request.serializedData()))
    }

    func close() {
        closed = true
        socket.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }
}
