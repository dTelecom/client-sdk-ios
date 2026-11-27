import Foundation

/// Both targets must have the same App Group entitlement and Info.plist value.
public enum BroadcastEndpoint {
    public static let infoKey = "DTelecomScreenShareAppGroup"

    public static func socketURL(in group: String) throws -> URL {
        guard !group.isEmpty,
              let directory = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            throw BroadcastError.missingGroup
        }
        let file = directory.appendingPathComponent("dt-screen")
        _ = try BroadcastSocketAddress(file)
        return file
    }

    public static let maximumFrameBytes = 2 * 1024 * 1024
}

public enum BroadcastError: LocalizedError {
    case missingGroup, pathTooLong, ended
    public var errorDescription: String? {
        switch self {
        case .missingGroup: return "Enable the same App Group for Rooms and its broadcast extension."
        case .pathTooLong: return "The shared screen capture socket path exceeds the platform limit."
        case .ended: return "The app ended screen sharing."
        }
    }
}
