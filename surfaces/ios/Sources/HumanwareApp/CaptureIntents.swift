import AppIntents
import Foundation
import Observation

/// Set by the capture intent, read by the Capture screen: "start recording now".
/// Lives in this file so the widget extension, which compiles this file alone
/// to offer the control, needs nothing else from the app.
@MainActor @Observable
public final class CaptureLaunch {
    public static let shared = CaptureLaunch()
    /// True until the Capture screen has started the requested recording.
    public var recordingRequested = false
}

/// Starts a voice capture. This is what the Action button, the Lock Screen and
/// Control Center control, Siri, and Shortcuts all run. It opens the app on the
/// Capture screen already recording; stopping sends.
///
/// Compiled for the iPhone simulator and iPhoneOS SDK, never run on a device.
/// Still to compare on a device: a recording intent that keeps the app in the
/// background (`AudioRecordingIntent` with a Live Activity), which avoids the
/// unlock but needs the Live Activity built.
public struct StartCaptureIntent: AppIntent {
    public static let title: LocalizedStringResource = "Start Capture"
    public static let description = IntentDescription("Opens ready to record a voice note for your inbox.")
    public static let openAppWhenRun = true

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        CaptureLaunch.shared.recordingRequested = true
        return .result()
    }
}
