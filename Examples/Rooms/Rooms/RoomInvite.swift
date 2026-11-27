import Foundation

enum Product {
    case meet, live
}

enum RoomRole: String, Decodable {
    case host, guest, viewer
}

enum InviteError: LocalizedError {
    case origin, room, name, details, rejectedHost, http(Int)
    var errorDescription: String? {
        switch self {
        case .origin: return "Use an invite from dTelecom Meet or Live."
        case .room: return "Use the complete /prejoin invite link from the Share button."
        case .name: return "Enter your name before joining."
        case .details: return "The invitation service returned invalid room details."
        case .rejectedHost: return "The host link was rejected. Request a new host link or use a guest invite."
        case .http(let status): return "The invitation service could not admit you (HTTP \(status))."
        }
    }
}

struct RoomInvite {
    let origin: URL
    let product: Product
    let room: String
    let hostKey: String?

    init(_ link: String) throws {
        let trusted = ["dtelecom-meet.vercel.app": Product.meet, "dtelecom-live.vercel.app": .live]
        guard let parts = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 443,
              let host = parts.host?.lowercased(), let product = trusted[host],
              let origin = URL(string: "https://\(host)") else { throw InviteError.origin }
        guard parts.percentEncodedPath == "/prejoin",
              let room = Self.value("room", in: parts.percentEncodedQuery),
              !room.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw InviteError.room }
        self.origin = origin
        self.product = product
        self.room = room
        hostKey = Self.value("host", in: parts.percentEncodedFragment).flatMap { $0.isEmpty ? nil : $0 }
    }

    // Share links use URLSearchParams form encoding in both the query and the host fragment.
    private static func value(_ name: String, in query: String?) -> String? {
        for field in (query ?? "").split(separator: "&") {
            let pair = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            func decode(_ text: Substring) -> String? {
                text.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
            }
            if decode(pair[0]) == name {
                return pair.count == 2 ? decode(pair[1]) : ""
            }
        }
        return nil
    }

    func joinRequest(name: String) throws -> URLRequest {
        let identity = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identity.isEmpty else { throw InviteError.name }
        var request = URLRequest(url: origin.appendingPathComponent("api/join"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var payload = ["identity": identity, "room": room]
        payload["hostKey"] = hostKey
        request.httpBody = try JSONEncoder().encode(payload)
        return request
    }

    func admission(name: String) async throws -> Admission {
        let (data, response) = try await URLSession.shared.data(for: joinRequest(name: name), delegate: IssuerRedirectPolicy())
        guard let response = response as? HTTPURLResponse else { throw InviteError.details }
        guard (200..<300).contains(response.statusCode) else { throw InviteError.http(response.statusCode) }
        return try readAdmission(data)
    }

    func readAdmission(_ data: Data) throws -> Admission {
        guard let result = try? JSONDecoder().decode(Admission.self, from: data), !result.token.isEmpty,
              result.role == .host || result.role == (product == .meet ? .guest : .viewer),
              ([result.wsUrl] + (result.fallbackUrls ?? [])).allSatisfy({
                  $0.scheme?.lowercased() == "wss" && $0.host?.isEmpty == false && $0.user == nil && $0.password == nil
              }) else { throw InviteError.details }
        if hostKey != nil, result.role != .host { throw InviteError.rejectedHost }
        return result
    }
}

private final class IssuerRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct Admission: Decodable {
    let token: String
    let wsUrl: URL
    let fallbackUrls: [URL]?
    let role: RoomRole
}

struct ChatMessage: Codable {
    static let topic = "lk-chat-topic"
    let message: String
    let timestamp: Int64?
    let type: String?

    init(_ text: String) {
        message = text
        timestamp = Int64(Date().timeIntervalSince1970 * 1000)
        type = "text"
    }

    static func read(_ data: Data, topic: String?) -> String? {
        guard topic == Self.topic, let payload = try? JSONDecoder().decode(Self.self, from: data),
              payload.type == nil || payload.type == "text" else { return nil }
        return payload.message
    }
}
