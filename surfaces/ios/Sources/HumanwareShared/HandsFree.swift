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

/// What a hands-free recording (started by Siri, Shortcuts, the Action button
/// or a control) leaves behind when something goes wrong: one plain-text note
/// queued as a capture marked `diagnostic`, so the failure names itself in the
/// inbox. It holds no audio, no transcript and no place. It is kept while the
/// recording runs, so a process that iOS ends mid-recording is reported at
/// the next launch.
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

    /// The conditions at one moment: the start, or when the fault was seen.
    public struct Conditions: Codable, Sendable, Equatable {
        /// Port type and name of each input and output, such as `BluetoothHFP "AirPods Pro"`.
        public var inputs: [String]
        public var outputs: [String]
        /// False while the device is locked (data protection).
        public var protectedDataAvailable: Bool
        public var liveActivitiesEnabled: Bool
        /// Where the app was: `active` (in front), `inactive` or `background`.
        public var app: String?
        /// Whether another app was playing audio.
        public var otherAudio: Bool?

        public init(inputs: [String], outputs: [String], protectedDataAvailable: Bool, liveActivitiesEnabled: Bool,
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
    public var os: String
    /// The app's version and build, as in the capture's `client`.
    public var app: String
    public var atStart: Conditions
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

    public init(startedAt: Date, os: String, app: String, atStart: Conditions) {
        self.startedAt = startedAt
        self.os = os
        self.app = app
        self.atStart = atStart
    }

    /// The note's text. `now` is the conditions when the report is sent.
    public func text(now: Conditions?) -> String {
        func yes(_ value: Bool) -> String { value ? "yes" : "no" }
        func list(_ ports: [String]) -> String { ports.isEmpty ? "none" : ports.joined(separator: ", ") }
        func conditions(_ c: Conditions) -> [String] {
            ["input: \(list(c.inputs))", "output: \(list(c.outputs))",
             "protected data available: \(yes(c.protectedDataAvailable))\(c.protectedDataAvailable ? "" : " (device locked)")",
             "Live Activities enabled: \(yes(c.liveActivitiesEnabled))"]
                + (c.app.map { ["app: \($0)"] } ?? [])
                + (c.otherAudio.map { ["other audio playing: \(yes($0))"] } ?? [])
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
        lines.append("Started: \(startedAt.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))")
        lines.append("iOS: \(os)")
        lines.append("App: \(app)")
        if let processAge { lines.append("App process age at start: " + String(format: "%.1f s", processAge)) }
        if let session { lines.append("Audio session: \(session)") }
        lines += conditions(atStart).map { "At start, " + $0 }
        if let now { lines += conditions(now).map { "At report, " + $0 } }
        lines.append("Microphone: \(microphone ?? "none")")
        if let setupFallback { lines.append("Microphone setup: \(setupFallback)") }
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
