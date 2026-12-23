import AVFAudio
import Foundation

/// The three sounds that tell the owner what a recording did without looking:
/// started (rising), saved (falling), failed (two low pulses). Synthesized
/// here as 16-bit mono WAV, so there is no audio file and no licence.
public enum CueTone: String, CaseIterable, Sendable {
    case started, saved, failed

    public static let sampleRate = 44_100

    /// Each note's pitch (Hz) and length (seconds); 0 Hz is a pause.
    var notes: [(hz: Double, seconds: Double)] {
        switch self {
        case .started: [(660, 0.09), (0, 0.03), (990, 0.12)]
        case .saved: [(990, 0.09), (0, 0.03), (660, 0.12)]
        case .failed: [(300, 0.14), (0, 0.08), (300, 0.14)]
        }
    }

    public var duration: TimeInterval { notes.reduce(0) { $0 + $1.seconds } }

    /// A complete WAV file. Each note fades in and out over 5 ms so it does not click.
    public var wav: Data {
        var samples: [Int16] = []
        for note in notes {
            let count = Int(note.seconds * Double(Self.sampleRate)), fade = Double(Self.sampleRate) * 0.005
            for i in 0..<count {
                let envelope = min(1, Double(i) / fade, Double(count - 1 - i) / fade)
                let value = note.hz == 0 ? 0 : sin(2 * .pi * note.hz * Double(i) / Double(Self.sampleRate)) * envelope * 0.35
                samples.append(Int16((value * 32_767).rounded()))
            }
        }
        func le<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        let bytes = UInt32(samples.count * 2)
        var data = Data("RIFF".utf8) + le(UInt32(36) + bytes) + Data("WAVEfmt ".utf8)
        data += le(UInt32(16)) + le(UInt16(1)) + le(UInt16(1)) + le(UInt32(Self.sampleRate))
        data += le(UInt32(Self.sampleRate * 2)) + le(UInt16(2)) + le(UInt16(16))
        data += Data("data".utf8) + le(bytes)
        for sample in samples { data += le(sample) }
        return data
    }
}

/// One try during a start: how long after the start was asked for, which
/// setup, and the error if it failed. A try at the audio session that
/// activated says what input the route had right after (`input`, `none` when
/// it had none; nil where no build read it). The recorder failing on an
/// activated session is a try of its own, with setup `recorder`.
public struct SessionTry: Codable, Sendable, Equatable {
    public var after: Double
    public var setup: String
    public var error: String?
    public var input: String?

    public init(after: Double, setup: String, error: (any Error)? = nil, input: String? = nil) {
        self.after = after
        self.setup = setup
        self.error = error.map { "\(($0 as NSError).domain) \(($0 as NSError).code)" }
        self.input = input
    }

    /// A failure that has no error code, in words.
    public init(after: Double, setup: String, failure: String) {
        self.after = after
        self.setup = setup
        self.error = failure
    }

    /// The result as the note prints it: the error, or `activated` with the input.
    var result: String { error ?? ("activated" + (input.map { ", input: \($0)" } ?? "")) }
}

/// What a hands-free recording (on the iPhone started by Siri, Shortcuts, the
/// Action button or a control; on the Watch by Siri, the Action button or the
/// complication) leaves behind when something goes wrong, or when it started
/// only after an earlier try failed: one plain-text note queued as a
/// capture marked `diagnostic`, so the failure names itself in the inbox. It holds no audio, no transcript and no place. It is kept while the
/// recording runs (`keep`), so a process that the system ends mid-recording
/// is reported at the next launch.
public struct HandsFreeReport: Codable, Sendable, Equatable {
    public struct Fault: Codable, Sendable, Equatable {
        public var step: String
        public var domain: String?
        public var code: Int?
        public var message: String?

        public init(step: String, error: (any Error)? = nil) {
            self.step = step
            if let error {
                let error = error as NSError
                domain = error.domain
                code = error.code
                message = error.localizedDescription
            }
        }

        public init(step: String, message: String?) {
            self.step = step
            self.message = message
        }
    }

    /// The conditions at one moment: the start, while recording, or when the fault was seen.
    public struct Conditions: Codable, Sendable, Equatable {
        /// Port type and name of each input and output, such as `BluetoothHFP "AirPods Pro"`.
        public var inputs: [String]
        public var outputs: [String]
        /// False while the device is locked (data protection); nil where the system does not say (the Watch).
        public var protectedDataAvailable: Bool?
        /// Nil on the Watch, which has no Live Activities.
        public var liveActivitiesEnabled: Bool?
        /// Where the app was: `active` (in front), `inactive` or `background`.
        public var app: String?
        /// Whether another app was playing audio.
        public var otherAudio: Bool?

        public init(inputs: [String], outputs: [String], protectedDataAvailable: Bool? = nil, liveActivitiesEnabled: Bool? = nil,
                    app: String? = nil, otherAudio: Bool? = nil) {
            self.inputs = inputs
            self.outputs = outputs
            self.protectedDataAvailable = protectedDataAvailable
            self.liveActivitiesEnabled = liveActivitiesEnabled
            self.app = app
            self.otherAudio = otherAudio
        }
    }

    public var startedAt: Date
    /// The recording's sequence key, when one was created.
    public var recording: String?
    /// `iOS` or `watchOS`; nil in a report an earlier build kept, which was the iPhone's.
    public var platform: String?
    public var os: String
    /// The app's version and build, as in the capture's `client`.
    public var app: String
    public var atStart: Conditions
    /// The route once the microphone runs: which input it records and where the tones play.
    public var whileRecording: Conditions?
    /// How long the app's process had run at the start: a fraction of a
    /// second means this start launched it.
    public var processAge: Double?
    /// The audio session asked for: exclusive, or mixing with other audio.
    public var session: String?
    public var faults: [Fault] = []
    /// The microphone the recorder used, and any fallback from the headset setup.
    public var microphone: String?
    public var setupFallback: String?
    /// What the audio system reported when it ended the recording.
    public var endDetail: String?
    public var savedSeconds: Double?
    public var interruption: String?
    /// What ran the start, as far as the system says.
    public var startedBy: String?
    /// Every try at the audio session, timed from when the start was asked for.
    public var sessionTries: [SessionTry]?
    /// Seconds after the start was asked for at which the intent returned
    /// with no recording yet; the tries after that ran without it.
    public var returnedWithout: Double?
    /// Whether the failure tone was heard, for a start that failed.
    public var failureTone: String?

    /// The start recorded only after an earlier try failed: the audio system
    /// refused the session, or the recorder could not start on one that activated.
    public var startedAfterFailedTry: Bool {
        guard let tries = sessionTries, tries.last?.error == nil else { return false }
        return tries.contains { $0.error != nil }
    }

    public init(startedAt: Date, platform: String = "iOS", os: String, app: String, atStart: Conditions) {
        self.startedAt = startedAt
        self.platform = platform
        self.os = os
        self.app = app
        self.atStart = atStart
    }

    /// The note's text. `now` is the conditions when the report is sent.
    public func text(now: Conditions?) -> String {
        func yes(_ value: Bool) -> String { value ? "yes" : "no" }
        func list(_ ports: [String]) -> String { ports.isEmpty ? "none" : ports.joined(separator: ", ") }
        // Appended one at a time: as one sum of optional arrays the compiler gives up type-checking it.
        func conditions(_ c: Conditions) -> [String] {
            var lines: [String] = ["input: \(list(c.inputs))", "output: \(list(c.outputs))"]
            if let available = c.protectedDataAvailable {
                lines.append("protected data available: \(yes(available))" + (available ? "" : " (device locked)"))
            }
            if let enabled = c.liveActivitiesEnabled { lines.append("Live Activities enabled: \(yes(enabled))") }
            if let app = c.app { lines.append("app: \(app)") }
            if let playing = c.otherAudio { lines.append("other audio playing: \(yes(playing))") }
            return lines
        }
        var lines = ["Hands-free recording diagnostic"]
        for (n, fault) in faults.enumerated() {
            lines.append("Failed step \(n + 1): \(fault.step)")
            if fault.domain != nil || fault.code != nil {
                lines.append("  error: \(fault.domain ?? "?") \(fault.code.map(String.init) ?? "?"): \(fault.message ?? "")")
            } else if let message = fault.message {
                lines.append("  detail: \(message)")
            }
        }
        if faults.isEmpty, startedAfterFailedTry { lines.append("Nothing failed: recording started after an earlier try failed (the audio session refused, or the recorder could not start on it)") }
        lines.append("Started: \(startedAt.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))")
        if let startedBy { lines.append("Started by: \(startedBy)") }
        lines.append("\(platform ?? "iOS"): \(os)")
        lines.append("App: \(app)")
        if let processAge { lines.append("App process age at start: " + String(format: "%.1f s", processAge)) }
        if let session { lines.append("Audio session: \(session)") }
        if let sessionTries, !sessionTries.isEmpty {
            lines.append("Audio session tries, in seconds after the start was asked for:")
            lines += sessionTries.map { String(format: "  +%.2f s ", $0.after) + "\($0.setup): \($0.result)" }
            if let returnedWithout {
                lines.append(String(format: "  the intent returned at +%.2f s with no recording yet; later tries ran after it", returnedWithout))
            }
        }
        lines += conditions(atStart).map { "At start, " + $0 }
        if let whileRecording { lines += conditions(whileRecording).map { "While recording, " + $0 } }
        if let now { lines += conditions(now).map { "At report, " + $0 } }
        lines.append("Microphone: \(microphone ?? "none")")
        if let setupFallback { lines.append("Microphone setup: \(setupFallback)") }
        if let failureTone { lines.append("Failure tone: \(failureTone)") }
        if let endDetail { lines.append("Audio system: \(endDetail)") }
        lines.append("Recording saved: " + (savedSeconds.map { String(format: "%.1f s", $0) } ?? "none"))
        if let interruption { lines.append("Ended interrupted: \(interruption)") }
        if let recording { lines.append("Recording: \(recording)") }
        return lines.joined(separator: "\n")
    }

    /// One sentence for Siri to speak: the reason, never a paragraph.
    public static func sentence(_ message: String) -> String {
        var text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if let end = text.range(of: ". ") { text = String(text[..<end.lowerBound]) }
        while text.hasSuffix(".") { text.removeLast() }
        return text.isEmpty ? "Recording didn't start." : text + "."
    }
}

// The steps of one hands-free recording, the same on the iPhone and the Watch.
extension HandsFreeReport {
    /// The recorder could not start: the note is sent at once.
    public mutating func failedToStart(_ error: any Error, setupFallback: String?) {
        faults.append(.init(step: "Starting the recorder", error: error))
        self.setupFallback = setupFallback
        recording = nil
    }

    /// The recorder runs. A headset that was there but not used is a fault:
    /// the recording goes on from the built-in microphone, and the note says why.
    public mutating func started(input: AudioInput?, setupFallback: String?, route: Conditions?) {
        microphone = input?.diagnostic
        whileRecording = route
        self.setupFallback = setupFallback
        if setupFallback != nil {
            faults.append(.init(step: "Recording from the headset microphone (the built-in microphone was used; see Microphone setup)"))
        }
    }

    /// The report to send once its recording has ended, or nil when nothing
    /// went wrong and the start recorded at the first try.
    public func ended(_ manifest: RecordingManifest, endDetail: String?) -> HandsFreeReport? {
        var report = self
        if manifest.state != .saved {
            report.faults.append(.init(step: "Recording ended interrupted", message: manifest.interruption))
        }
        guard !report.faults.isEmpty || report.startedAfterFailedTry else { return nil }
        report.savedSeconds = manifest.duration
        report.interruption = manifest.interruption
        report.endDetail = endDetail
        return report
    }

    /// A report kept by a process that ended mid-recording, completed with
    /// what recovery saved. Run after recovery at the next launch.
    public func orphaned(queue: CaptureQueue?, recordings: RecordingStore) async -> HandsFreeReport {
        var report = self
        report.faults.append(.init(step: "The app's process ended while recording (\(platform ?? "iOS") ended it or it crashed); recovered at the next launch"))
        if let key = report.recording {
            if let item = await queue?.record(sequenceKey: key) {
                report.savedSeconds = item.recording?.duration
                report.interruption = item.recording?.interruption
            } else if let manifest = await recordings.list().first(where: { $0.identity.sequenceKey == key }) {
                report.savedSeconds = manifest.duration
                report.interruption = manifest.interruption
            }
        }
        return report
    }

    static let keptKey = "HandsFreeRecordingInProgress"

    /// Keeps the running recording's report in the app's defaults, or removes it (nil).
    public static func keep(_ report: HandsFreeReport?, in defaults: UserDefaults = .standard) {
        if let report, let data = try? JSONEncoder().encode(report) {
            defaults.set(data, forKey: keptKey)
        } else {
            defaults.removeObject(forKey: keptKey)
        }
    }

    /// Reads and removes the kept report, so it is reported at most once.
    public static func takeKept(from defaults: UserDefaults = .standard) -> HandsFreeReport? {
        defer { defaults.removeObject(forKey: keptKey) }
        return defaults.data(forKey: keptKey).flatMap { try? JSONDecoder().decode(HandsFreeReport.self, from: $0) }
    }
}

extension AudioInput {
    /// For a diagnostic: `BluetoothHFP "AirPods Pro", 16000 Hz, 1 channel`.
    public var diagnostic: String {
        "\(portType ?? "?") \"\(name ?? "?")\", \(Int(sampleRate)) Hz, \(channels) channel\(channels == 1 ? "" : "s")"
    }
}

#if os(iOS) || os(watchOS)
extension AVAudioSessionPortDescription {
    /// For a diagnostic: `BluetoothHFP "AirPods Pro"`.
    public var diagnostic: String { "\(portType.rawValue) \"\(portName)\"" }
}

extension HandsFreeReport.Conditions {
    /// The audio route and other audio now, with what only the caller's platform knows.
    @MainActor
    public static func now(app: String, protectedDataAvailable: Bool? = nil, liveActivitiesEnabled: Bool? = nil) -> Self {
        let session = AVAudioSession.sharedInstance(), route = session.currentRoute
        return .init(inputs: route.inputs.map(\.diagnostic), outputs: route.outputs.map(\.diagnostic),
                     protectedDataAvailable: protectedDataAvailable, liveActivitiesEnabled: liveActivitiesEnabled,
                     app: app, otherAudio: session.isOtherAudioPlaying)
    }
}
#endif
