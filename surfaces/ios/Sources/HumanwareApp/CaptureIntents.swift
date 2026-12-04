import AppIntents
import Foundation
#if canImport(ActivityKit)
import ActivityKit
#endif

// Shared by the app and the widget extension: the control and the Live
// Activity's Stop button name these intent types, and the Live Activity's
// attributes are the app's own. Their `perform` runs only in the app, because
// they are Live Activity intents (see below); in the extension nothing is
// registered as the recorder.

/// What the recording intents drive: the app's `CaptureCenter`, registered at launch.
@MainActor public protocol CaptureControlling: AnyObject {
    func startRecording() async throws
    func stopRecording() async
}

@MainActor public enum CaptureIntentTarget {
    public static var current: (any CaptureControlling)?
}

/// Why a recording intent did not start, in words Siri and the Lock Screen show.
public struct CaptureIntentError: Error, CustomLocalizedStringResourceConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var localizedStringResource: LocalizedStringResource { "\(message)" }
}

#if os(iOS)
/// Starts a voice capture without opening the app. This is what the Action
/// button, the Lock Screen and Control Center control, Siri, and Shortcuts all
/// run. Recording goes through the same recorder and store as the app's
/// button, and a Live Activity shows the elapsed time and Stop for as long as
/// it records.
///
/// `AudioRecordingIntent` tells the system the app records audio, so it shows
/// the recording indicator; Apple requires a Live Activity to start with the
/// recording, or the recording stops. `LiveActivityIntent` makes the system
/// launch the app's process without opening the app to run it, and lets that
/// process start the Live Activity from the background.
///
/// Compiled for the iPhone simulator and iPhoneOS SDKs, never run on a device.
public struct StartCaptureIntent: AudioRecordingIntent, LiveActivityIntent {
    public static let title: LocalizedStringResource = "Start Capture"
    public static let description = IntentDescription("Records a voice note for your inbox. Stop it from the Lock Screen or the app.")

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        guard let target = CaptureIntentTarget.current else {
            throw CaptureIntentError("Open the app once to finish setting it up, then try again.")
        }
        do {
            try await target.startRecording()
        } catch {
            throw CaptureIntentError((error as? LocalizedError)?.errorDescription ?? "Recording could not start.")
        }
        return .result()
    }
}

/// Stops the recording and saves it on this device; the Live Activity's Stop
/// button and Siri run it. Sending follows by itself.
public struct StopCaptureIntent: LiveActivityIntent {
    public static let title: LocalizedStringResource = "Stop Capture"
    public static let description = IntentDescription("Stops the voice note and saves it on this device, then sends it.")

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        await CaptureIntentTarget.current?.stopRecording()
        return .result()
    }
}

#endif

#if canImport(ActivityKit) && os(iOS)
/// The recording's Live Activity. Nothing about the recording is shown but
/// that it runs and since when; the elapsed time counts on the device itself.
public struct RecordingActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable, Sendable {
        /// When the microphone started.
        public var startedAt: Date
        public init(startedAt: Date) { self.startedAt = startedAt }
    }

    public init() {}
}
#endif
