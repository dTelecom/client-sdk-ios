import AVFoundation
import SwiftUI
import VisionKit

struct InviteScanner: View {
    let didRead: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var allowed = false
    @State private var issue: String?

    var body: some View {
        NavigationStack {
            Group {
                if let issue { Text(issue).padding() }
                else if allowed { ScannerCamera(didRead: didRead) { issue = $0 } }
                else { ProgressView() }
            }
            .navigationTitle("Scan invite QR")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Cancel") { dismiss() } }
            .task {
                guard DataScannerViewController.isSupported else {
                    issue = "Scanning is unavailable on this device. Paste the invite link instead."
                    return
                }
                let permission = await AVCaptureDevice.requestAccess(for: .video)
                guard !Task.isCancelled else { return }
                guard permission else {
                    issue = "Allow camera access in Settings to scan, or paste the invite link."
                    return
                }
                guard DataScannerViewController.isAvailable else {
                    issue = "The camera is unavailable. Paste the invite link instead."
                    return
                }
                allowed = true
            }
        }
    }
}

private struct ScannerCamera: UIViewControllerRepresentable {
    let didRead: (String) -> Void
    let failed: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(didRead: didRead, failed: failed) }
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                               recognizesMultipleItems: false, isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        return scanner
    }
    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
        guard !scanner.isScanning && !context.coordinator.finished else { return }
        do { try scanner.startScanning() }
        catch {
            context.coordinator.finished = true
            DispatchQueue.main.async { failed("Unable to start the camera. Paste the invite link instead.") }
        }
    }
    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let didRead: (String) -> Void
        let failed: (String) -> Void
        var finished = false
        init(didRead: @escaping (String) -> Void, failed: @escaping (String) -> Void) {
            self.didRead = didRead
            self.failed = failed
        }
        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !finished else { return }
            for case .barcode(let barcode) in addedItems {
                if let value = barcode.payloadStringValue {
                    finished = true
                    dataScanner.stopScanning()
                    didRead(value)
                    return
                }
            }
        }
        func dataScanner(_ dataScanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            finished = true
            failed("Scanning stopped. Paste the invite link or reopen the scanner.")
        }
    }
}
