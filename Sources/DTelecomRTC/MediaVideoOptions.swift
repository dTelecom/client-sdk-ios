import Foundation
import LiveKitWebRTC

public enum RTCVideoCodec: String, Sendable { case vp8 = "VP8", h264 = "H264" }

public struct RTCVideoPublishOptions: Sendable {
    public let simulcast: Bool
    public let codec: RTCVideoCodec
    public init(simulcast: Bool = true, codec: RTCVideoCodec = .vp8) {
        self.simulcast = simulcast
        self.codec = codec
    }
}

// One descriptor drives both the server's addTrack request and the native RTP sender.
struct MediaVideoLayer {
    let rid: String?
    let scale: Double
    let bitrate: Int
    let frameRate: Int
    let width: Int
    let height: Int

    var signal: Livekit_VideoLayer {
        var layer = Livekit_VideoLayer()
        layer.width = UInt32(clamping: Int(Double(width) / scale))
        layer.height = UInt32(clamping: Int(Double(height) / scale))
        layer.bitrate = UInt32(clamping: bitrate)
        switch rid { case "q": layer.quality = .low; case "h": layer.quality = .medium; default: layer.quality = .high }
        return layer
    }

    var encoding: LKRTCRtpEncodingParameters {
        let encoding = LKRTCRtpEncodingParameters()
        encoding.rid = rid
        encoding.isActive = true
        encoding.maxBitrateBps = NSNumber(value: bitrate)
        encoding.maxFramerate = NSNumber(value: frameRate)
        encoding.scaleResolutionDownBy = NSNumber(value: scale)
        return encoding
    }

    static func layers(width: Int, height: Int, screen: Bool, options: RTCVideoPublishOptions) -> [MediaVideoLayer] {
        let largest = max(width, height)
        let fps = screen ? 15 : 30
        let fullRate: Int
        if screen { fullRate = largest > 1280 ? 2_500_000 : 1_000_000 }
        else if largest > 1280 { fullRate = 3_000_000 }
        else if largest >= 960 { fullRate = 1_700_000 }
        else if largest >= 480 { fullRate = 300_000 }
        else { fullRate = 120_000 }
        func layer(_ rid: String?, _ scale: Double, _ bitrate: Int) -> MediaVideoLayer {
            MediaVideoLayer(rid: rid, scale: max(scale, 1), bitrate: bitrate, frameRate: fps, width: width, height: height)
        }
        guard options.simulcast, largest >= 480 else { return [layer(nil, 1, fullRate)] }
        if screen { return [layer("q", 2, 150_000), layer("h", 1, fullRate)] }
        let shortSide = Double(min(width, height))
        let low = layer("q", shortSide / 180, 120_000)
        if largest < 960 { return [low, layer("h", 1, fullRate)] }
        return [low, layer("h", shortSide / 360, 300_000), layer("f", 1, fullRate)]
    }
}
