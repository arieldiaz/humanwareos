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

/// What the app can be opened straight into. The Home Screen quick actions
/// (a long press on the app's icon), `OpenCaptureIntent` and the controls that
/// run it are all made from these four, in this order.
public enum CaptureAction: String, CaseIterable, Sendable, AppEnum {
    case photo, voice, meal, note

    public static let typeDisplayRepresentation: TypeDisplayRepresentation = "Capture Action"
    public static let caseDisplayRepresentations: [CaptureAction: DisplayRepresentation] = [
        .photo: "Take Photo", .voice: "Voice Note", .meal: "Log Meal", .note: "Quick Note",
    ]

    public var title: String {
        Self.caseDisplayRepresentations[self].map { String(localized: $0.title) } ?? rawValue
    }

    public var symbol: String {
        switch self {
        case .photo: "camera"
        case .voice: "mic"
        case .meal: "fork.knife"
        case .note: "square.and.pencil"
        }
    }

    /// One word, for a small tile: the Home Screen widget's and the home screen's.
    public var shortTitle: String {
        switch self {
        case .photo: "Photo"
        case .voice: "Voice"
        case .meal: "Meal"
        case .note: "Note"
        }
    }
}

extension CaptureAction {
    static let linkScheme = "humanware-capture"

    /// The address a tile of the Home Screen widget opens the app with. iOS
    /// hands a widget's link only to the widget's own app, so the scheme is
    /// not registered and no other app can open the app this way.
    public var link: URL { URL(string: "\(Self.linkScheme)://\(rawValue)") ?? URL(fileURLWithPath: "/") }

    /// The action a widget tile's link names, or nil for any other address.
    public init?(link: URL) {
        guard link.scheme == Self.linkScheme, let name = link.host() else { return nil }
        self.init(rawValue: name)
    }
}

/// Widget kinds the app names when it asks the system to redraw one.
public enum CaptureWidgetKind {
    /// The Lock Screen's Today widget, which draws the dashboard feed.
    public static let today = "humanware.lock.today"
}

/// What the recording intent knows about one start, for the diagnostic.
public struct HandsFreeRequest: Sendable {
    /// When `perform` began.
    public var asked: Date
    /// iOS 27's `isVoiceOnly`: Siri with no screen to show anything on. Nil
    /// before iOS 27. The system says nothing else about what ran an intent,
    /// so the Action button, a control, Shortcuts and Siri on a lit screen
    /// cannot be told apart.
    public var voiceOnly: Bool?

    public init(asked: Date = Date(), voiceOnly: Bool? = nil) {
        self.asked = asked
        self.voiceOnly = voiceOnly
    }

    public var startedBy: String {
        switch voiceOnly {
        case true?: "Siri, voice only"
        case false?: "the recording intent, not voice only (the Action button, a control, Shortcuts, or Siri with the screen)"
        case nil: "the recording intent (this iOS does not say whether by voice only)"
        }
    }
}

/// What the intents drive: the app's `CaptureCenter`, registered at launch.
@MainActor public protocol CaptureControlling: AnyObject {
    /// Starts recording without the app on screen. Throws a one-sentence
    /// `CaptureIntentError` for a failure it knows before it returns; returns
    /// false if a recording was already running or starting.
    func startHandsFree(_ request: HandsFreeRequest) async throws -> Bool
    #if os(iOS)
    func startKeyboard() throws
    #endif
    func stopRecording() async
    /// Brings the Capture screen forward already doing this.
    func open(_ action: CaptureAction)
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
public struct KeyboardDictationIntent: AudioRecordingIntent, LiveActivityIntent {
    public static let title: LocalizedStringResource = "Dictate"
    public static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    public init() {}
    @MainActor public func perform() async throws -> some IntentResult {
        guard let target = CaptureIntentTarget.current else { throw CaptureIntentError("Open the app first.") }
        try target.startKeyboard()
        return .result()
    }
}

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
/// Siri says nothing on success (the start tone is the signal). A failure
/// known before `perform` returns is thrown as one sentence, which is how an
/// intent reports failure to the system; on a phone Siri has run three failed
/// starts without the owner hearing anything, so the failure tone and the
/// diagnostic note in the inbox do not depend on it (see `CaptureCenter`).
///
/// Compiled for the iPhone simulator and iPhoneOS SDKs, never run on a device.
public struct StartCaptureIntent: AudioRecordingIntent, LiveActivityIntent {
    public static let title: LocalizedStringResource = "Start Capture"
    public static let description = IntentDescription("Records a voice note for your inbox. Stop it from the Lock Screen or the app.")
    /// Stated, not left to the default, which is the same value: the build's
    /// intent metadata records whether an intent states its policy
    /// (`isAuthPolExplicit`), and a start from a pocket must never wait for an
    /// unlock. Nothing else here may ask for one either: no foreground mode,
    /// and it never opens the app. `check-intent-metadata.py` fails a build
    /// where any of that changes.
    public static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        guard let target = CaptureIntentTarget.current else {
            throw CaptureIntentError("Open the app once to finish setting it up, then try again.")
        }
        var request = HandsFreeRequest()
        if #available(iOS 27.0, *) { request.voiceOnly = systemContext.isVoiceOnly }
        // No spoken dialog on success: the start tone is the signal, and Siri
        // speaking over a microphone that has just opened could interrupt it.
        _ = try await target.startHandsFree(request)
        return .result()
    }
}

/// Stops the recording and saves it on this device; the Live Activity's Stop
/// button and Siri run it. Sending follows by itself.
public struct StopCaptureIntent: LiveActivityIntent {
    public static let title: LocalizedStringResource = "Stop Capture"
    public static let description = IntentDescription("Stops the voice note and saves it on this device, then sends it.")
    /// Stated for the same reason as the start's: "Stop … log" comes from the
    /// same pocket.
    public static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        await CaptureIntentTarget.current?.stopRecording()
        return .result()
    }
}

/// Opens the app on the Capture screen already doing one thing: the camera,
/// the camera for a meal, the note field with the keyboard up, or recording.
/// Siri, Shortcuts, Spotlight and the controls beside Capture run it; the
/// Home Screen quick actions reach the same place without it (see
/// `SceneDelegate`). Unlike `StartCaptureIntent` it always opens the app,
/// because a camera or a keyboard needs the screen.
///
/// Compiled for the iPhone simulator and iPhoneOS SDKs, never run on a device.
public struct OpenCaptureIntent: OpenIntent {
    public static let title: LocalizedStringResource = "Open Capture"
    public static let description = IntentDescription("Opens the app ready to take a photo, record a voice note, log a meal or type a note.")

    @Parameter(title: "Action") public var target: CaptureAction

    public init() {}
    public init(_ target: CaptureAction) { self.target = target }

    @MainActor
    public func perform() async throws -> some IntentResult {
        guard let center = CaptureIntentTarget.current else {
            throw CaptureIntentError("Open the app once to finish setting it up, then try again.")
        }
        center.open(target)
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
