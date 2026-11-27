import CoreImage
import Foundation
import ImageIO
import ReplayKit

/// Subclass this handler in a ReplayKit Broadcast Upload Extension.
open class DTelecomBroadcastSampleHandler: RPBroadcastSampleHandler {
    private let queue = DispatchQueue(label: "org.dtelecom.broadcast")
    private let busy = DispatchSemaphore(value: 1)
    private let context = CIContext()
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private var connection: BroadcastSocket?
    private var ready = false
    private var lastFrame = CMTime.invalid

    open override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        do {
            let group = Bundle.main.object(forInfoDictionaryKey: BroadcastEndpoint.infoKey) as? String ?? ""
            let socket = try BroadcastEndpoint.socketURL(in: group)
            queue.async { [self] in
                do {
                    self.lastFrame = .invalid
                    self.connection = try BroadcastSocket.connect(to: socket, queue: self.queue) { [weak self] result in
                        guard let self else { return }
                        switch result {
                        case let .success(client):
                            guard self.connection === client else { return }
                            self.ready = true
                            client.readExactly(1) { [weak self, weak client] _ in
                                guard let self, let client, self.connection === client else { return }
                                self.finishBroadcastWithError(BroadcastError.ended)
                            }
                        case let .failure(error): self.finishBroadcastWithError(error)
                        }
                    }
                } catch { self.finishBroadcastWithError(error) }
            }
        } catch {
            finishBroadcastWithError(error)
        }
    }

    open override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video, busy.wait(timeout: .now()) == .success else { return }
        queue.async {
            guard let connection = self.connection, self.ready,
                  let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                self.busy.signal()
                return
            }
            let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            if self.lastFrame.isNumeric && CMTimeGetSeconds(time - self.lastFrame) < 1.0 / 15.0 {
                self.busy.signal()
                return
            }
            self.lastFrame = time
            let orientation = CMGetAttachment(sampleBuffer, key: RPVideoSampleOrientationKey as CFString,
                                             attachmentModeOut: nil) as? NSNumber
            var picture = CIImage(cvPixelBuffer: pixelBuffer).oriented(forExifOrientation: orientation?.int32Value ?? 1)
            let scale = min(1, 1280 / max(picture.extent.width, picture.extent.height, 1))
            picture = picture.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            guard let encoded = self.context.jpegRepresentation(of: picture, colorSpace: self.colorSpace,
                      options: [.init(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.7]),
                  encoded.count <= BroadcastEndpoint.maximumFrameBytes else {
                self.busy.signal()
                return
            }
            var size = UInt32(encoded.count).bigEndian
            var message = withUnsafeBytes(of: &size) { Data($0) }
            message.append(encoded)
            connection.write(message) { error in
                self.busy.signal()
                if let error, self.connection === connection { self.finishBroadcastWithError(error) }
            }
        }
    }

    open override func broadcastFinished() {
        queue.async {
            let client = self.connection
            self.connection = nil
            self.ready = false
            client?.close()
        }
    }
}
