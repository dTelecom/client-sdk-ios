import DTelecomNative
import Foundation

/// Optional CallKit integration. Process pending actions on the main actor and
/// acknowledge each ID after the app has applied it successfully.
public typealias SystemCalls = DTRTCSystemCalls

/// Installs a native microphone processor before encoding and encryption.
public typealias MicrophoneProcessing = DTRTCAudioProcessing

public let systemCallActionNotification = Notification.Name("dTelecomCallActionAvailable")
