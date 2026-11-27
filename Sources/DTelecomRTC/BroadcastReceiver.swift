import CoreImage
import DTelecomBroadcast
import Foundation

/// Receives a single ReplayKit extension stream inside the app's group container.
final class BroadcastReceiver {
    private let listener: BroadcastSocketListener
    private let queue = DispatchQueue(label: "org.dtelecom.screen.receiver")
    private let context = CIContext()
    private var client: BroadcastSocket?
    private var stopped = false
    private let onFrame: (CVPixelBuffer) -> Void
    private let onEnded: () -> Void

    convenience init(group: String, onFrame: @escaping (CVPixelBuffer) -> Void, onEnded: @escaping () -> Void) throws {
        try self.init(socketURL: BroadcastEndpoint.socketURL(in: group), onFrame: onFrame, onEnded: onEnded)
    }

    init(socketURL url: URL, onFrame: @escaping (CVPixelBuffer) -> Void, onEnded: @escaping () -> Void) throws {
        listener = try BroadcastSocketListener(url: url, queue: queue)
        self.onFrame = onFrame
        self.onEnded = onEnded
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard !self.stopped else { continuation.resume(throwing: CancellationError()); return }
                do {
                    try self.listener.start(accepted: { [weak self] connection in
                        guard let self, !self.stopped, self.client == nil else { connection.close(); return }
                        self.client = connection
                        self.readLength(from: connection)
                    }, failed: { [weak self] in self?.onEnded() })
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    func stop() {
        queue.sync {
            self.stopped = true
            self.client?.close()
            self.client = nil
            self.listener.stop()
        }
    }

    private func readLength(from connection: BroadcastSocket) {
        connection.readExactly(4) { [weak self] data in
            guard let self, self.client === connection, !self.stopped else { return }
            guard let data else { self.onEnded(); return }
            let size = data.reduce(0) { ($0 << 8) | Int($1) }
            guard size > 0, size <= BroadcastEndpoint.maximumFrameBytes else { self.onEnded(); return }
            connection.readExactly(size) { [weak self] body in
                guard let self, self.client === connection, !self.stopped else { return }
                guard let body else { self.onEnded(); return }
                if let image = CIImage(data: body) {
                    let width = image.extent.width, height = image.extent.height
                    if (1...1280).contains(width), (1...1280).contains(height) {
                        var buffer: CVPixelBuffer?
                        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
                        if CVPixelBufferCreate(nil, Int(width), Int(height), kCVPixelFormatType_32BGRA,
                                               attrs, &buffer) == kCVReturnSuccess, let buffer {
                            self.context.render(image, to: buffer)
                            self.onFrame(buffer)
                        }
                    }
                }
                self.readLength(from: connection)
            }
        }
    }
}
