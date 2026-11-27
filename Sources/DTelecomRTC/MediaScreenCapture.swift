import AVFoundation
import DTelecomBroadcast
import ImageIO
import LiveKitWebRTC
import ReplayKit

/// Captures the contents of the host app with ReplayKit's system consent UI.
@MainActor
final class MediaScreenCapture {
    private let factory: LKRTCPeerConnectionFactory
    private let recorder = RPScreenRecorder.shared()
    private var captureID: UUID?
    private var broadcast: BroadcastReceiver?
    var onEnded: (() -> Void)?

    init(factory: LKRTCPeerConnectionFactory) {
        self.factory = factory
    }

    func start() async throws -> LKRTCVideoTrack {
        guard captureID == nil else {
            throw ScreenCaptureError.unavailable
        }
        let id = UUID()
        captureID = id
        let source = factory.videoSource(forScreenCast: true)
        let capturer = LKRTCVideoCapturer(delegate: source)
        let track = factory.videoTrack(with: source, trackId: UUID().uuidString)
        do {
            if let group = Bundle.main.object(forInfoDictionaryKey: BroadcastEndpoint.infoKey) as? String {
                let started = DispatchTime.now().uptimeNanoseconds
                let receiver = try BroadcastReceiver(group: group, onFrame: { buffer in
                    let frame = LKRTCVideoFrame(buffer: LKRTCCVPixelBuffer(pixelBuffer: buffer),
                        rotation: ._0, timeStampNs: Int64(DispatchTime.now().uptimeNanoseconds - started))
                    source.capturer(capturer, didCapture: frame)
                }, onEnded: { [weak self] in
                    Task { @MainActor in
                        guard let self, self.captureID == id else { return }
                        self.onEnded?()
                    }
                })
                broadcast = receiver
                try await receiver.start()
                guard captureID == id else { throw CancellationError() }
                return track
            }
            guard recorder.isAvailable, !recorder.isRecording else { throw ScreenCaptureError.unavailable }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                recorder.startCapture(handler: { sample, type, error in
                    if error != nil {
                        Task { @MainActor [weak self] in
                            guard let self, self.captureID == id else { return }
                            self.onEnded?()
                        }
                        return
                    }
                    guard type == .video,
                          let buffer = CMSampleBufferGetImageBuffer(sample) else { return }
                    let time = CMTimeConvertScale(CMSampleBufferGetPresentationTimeStamp(sample),
                                                  timescale: 1_000_000_000, method: .default)
                    guard time.isNumeric else { return }
                    let orientation = CMGetAttachment(sample, key: RPVideoSampleOrientationKey as CFString,
                                                      attachmentModeOut: nil) as? NSNumber
                    let rotation: LKRTCVideoRotation
                    switch orientation?.uint32Value {
                    case CGImagePropertyOrientation.left.rawValue: rotation = ._90
                    case CGImagePropertyOrientation.down.rawValue: rotation = ._180
                    case CGImagePropertyOrientation.right.rawValue: rotation = ._270
                    default: rotation = ._0
                    }
                    let frame = LKRTCVideoFrame(buffer: LKRTCCVPixelBuffer(pixelBuffer: buffer),
                                                rotation: rotation, timeStampNs: time.value)
                    source.capturer(capturer, didCapture: frame)
                }, completionHandler: { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                })
            }
        } catch {
            if captureID == id { broadcast?.stop(); broadcast = nil; captureID = nil }
            throw error
        }
        guard captureID == id else {
            if recorder.isRecording { recorder.stopCapture { _ in } }
            throw CancellationError()
        }
        return track
    }

    func stop() {
        guard captureID != nil else { return }
        captureID = nil
        if let broadcast {
            self.broadcast = nil
            broadcast.stop()
            return
        }
        if recorder.isRecording { recorder.stopCapture { _ in } }
    }

    private enum ScreenCaptureError: LocalizedError {
        case unavailable
        var errorDescription: String? { "Screen recording is unavailable." }
    }
}
