import AVFoundation
import LiveKitWebRTC
import UIKit
import SwiftUI

@MainActor
final class MediaCamera {
    let track: LKRTCVideoTrack
    private let capturer: LKRTCCameraVideoCapturer
    private var device: AVCaptureDevice?
    private(set) var dimensions = (1280, 720)

    init(factory: LKRTCPeerConnectionFactory) {
        let source = factory.videoSource()
        capturer = LKRTCCameraVideoCapturer(delegate: source)
        track = factory.videoTrack(with: source, trackId: UUID().uuidString)
    }

    func start() async throws {
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            throw MediaError.setup("Camera permission is required.")
        }
        let devices = LKRTCCameraVideoCapturer.captureDevices()
        guard let device = devices.first(where: { $0.position == .front }) ?? devices.first else {
            throw MediaError.setup("Camera unavailable on this device.")
        }
        try await start(device)
    }

    private func start(_ selected: AVCaptureDevice) async throws {
        let formats = LKRTCCameraVideoCapturer.supportedFormats(for: selected)
        let preferredPixelFormat = capturer.preferredOutputPixelFormat()
        let score: (AVCaptureDevice.Format) -> Int = { format in
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let mismatch = CMFormatDescriptionGetMediaSubType(format.formatDescription) == preferredPixelFormat ? 0 : 1
            return Int(abs(size.width - 1280) + abs(size.height - 720)) * 2 + mismatch
        }
        guard let format = formats.min(by: { score($0) < score($1) }),
              let fpsRange = format.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) else {
            throw MediaError.setup("This camera has no supported capture format.")
        }
        let fps = Int(max(fpsRange.minFrameRate, min(30, fpsRange.maxFrameRate)))
        try await capturer.startCapture(with: selected, format: format, fps: fps)
        let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        dimensions = (Int(size.width), Int(size.height))
        device = selected
    }

    func switchCamera() async throws {
        let next = LKRTCCameraVideoCapturer.captureDevices().first {
            $0.position != device?.position && $0.position != .unspecified
        }
        guard let next else { throw MediaError.setup("A second camera is unavailable.") }
        try await start(next)
    }

    func pause() async { await capturer.stopCapture() }
    func resume() async throws {
        if let device { try await start(device) } else { try await start() }
    }
    func stop() { capturer.stopCapture(); device = nil }
}

/// A native Metal-backed track view. Assign nil when a tile loses its publication.
public final class DTVideoRenderer: UIView {
    private let video = LKRTCMTLVideoView(frame: .zero)
    public private(set) var track: LKRTCVideoTrack?

    public override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        addSubview(video)
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        clipsToBounds = true
        addSubview(video)
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        video.bounds = bounds
        video.center = CGPoint(x: bounds.midX, y: bounds.midY)
    }

    public func display(_ newTrack: LKRTCVideoTrack?, mirror: Bool = false, fill: Bool = true) {
        if track !== newTrack {
            track?.remove(video)
            track = newTrack
            video.renderFrame(nil)
            newTrack?.add(video)
        }
        video.videoContentMode = fill ? .scaleAspectFill : .scaleAspectFit
        video.transform = mirror ? CGAffineTransform(scaleX: -1, y: 1) : .identity
    }

    deinit { track?.remove(video) }
}

/// Renders a published camera or screen share in SwiftUI.
public struct RTCVideoView: UIViewRepresentable {
    private let track: LKRTCVideoTrack?
    private let mirror: Bool
    private let fill: Bool

    public init(track: LKRTCVideoTrack?, mirror: Bool = false, fill: Bool = true) {
        self.track = track
        self.mirror = mirror
        self.fill = fill
    }

    public func makeUIView(context: Context) -> DTVideoRenderer { DTVideoRenderer(frame: .zero) }

    public func updateUIView(_ view: DTVideoRenderer, context: Context) {
        view.display(track, mirror: mirror, fill: fill)
    }

    public static func dismantleUIView(_ view: DTVideoRenderer, coordinator: Void) { view.display(nil) }
}

/// App-owned camera preview, usable before credentials are available.
@MainActor
public final class RTCCameraPreview: ObservableObject {
    @Published public private(set) var track: LKRTCVideoTrack?
    private var capture: MediaCamera?
    private var preparing: Task<Void, Error>?
    private var generation = UUID()

    public init() {}

    public func start() async throws {
        if track != nil { return }
        if let preparing { try await preparing.value; return }
        let current = generation
        let next = MediaCamera(factory: MediaTransport.factory)
        let task = Task { @MainActor in
            try await next.start()
            guard generation == current, !Task.isCancelled else { next.stop(); throw CancellationError() }
            capture = next
            track = next.track
        }
        preparing = task
        defer { if generation == current { preparing = nil } }
        try await task.value
    }

    public func switchCamera() async throws {
        guard let capture else { throw MediaError.setup("Start the camera preview first.") }
        try await capture.switchCamera()
    }

    public func stop() {
        generation = UUID()
        preparing?.cancel()
        preparing = nil
        capture?.stop()
        capture = nil
        track = nil
    }

    func takeCapture() -> MediaCamera? {
        let result = capture
        generation = UUID()
        capture = nil
        track = nil
        return result
    }
}
