import Foundation

// A video session is one sitting on a tripod: one or more takes, each a whole
// movie file, a label and an optional note. These are its records. The wire
// form is `humanware.video-session/1`, exactly as the service documents it;
// everything else here (phase, delivery) stays on this device.

/// What ended a take. `stop` is the owner; the rest happened to the take.
public enum VideoEndedBy: String, Codable, Sendable, Equatable {
    case stop, interrupted, background, thermal, storage, error, recovered
}

/// One movie file of a session, as the manifest lists it.
public struct VideoTake: Codable, Sendable, Equatable {
    /// 1 to 99.
    public var index: Int
    public var bytes: Int64
    /// Lowercase hex SHA-256 of the file.
    public var sha256: String
    public var startedAt: String
    public var durationSeconds: Double
    public var endedBy: VideoEndedBy

    public init(index: Int, bytes: Int64, sha256: String, startedAt: String, durationSeconds: Double, endedBy: VideoEndedBy) {
        self.index = index
        self.bytes = bytes
        self.sha256 = sha256
        self.startedAt = startedAt
        self.durationSeconds = durationSeconds
        self.endedBy = endedBy
    }
}

/// What the camera actually recorded with, as the phone read it back, not
/// what was asked for. `videoBitRate` is absent when the output kept its own
/// default and the phone could not read it.
public struct VideoSettings: Codable, Sendable, Equatable {
    public var width: Int
    public var height: Int
    public var fps: Int
    public var codec: String
    public var videoBitRate: Int?
    public var audio: Bool
    /// `wide` or `ultrawide`.
    public var lens: String

    public init(width: Int, height: Int, fps: Int, codec: String, videoBitRate: Int?, audio: Bool, lens: String) {
        self.width = width
        self.height = height
        self.fps = fps
        self.codec = codec
        self.videoBitRate = videoBitRate
        self.audio = audio
        self.lens = lens
    }
}

/// Something that happened during the session worth keeping, such as the phone getting hot.
public struct VideoEvent: Codable, Sendable, Equatable {
    public var at: String
    public var kind: String
    public var detail: String

    public init(at: String, kind: String, detail: String) {
        self.at = at
        self.kind = kind
        self.detail = detail
    }
}

/// The manifest, as the service reads it.
public struct VideoSessionManifest: Codable, Sendable, Equatable {
    public static let schema = "humanware.video-session/1"
    public var schema: String
    public var sessionId: String
    /// Optional: the owner may never tag the session.
    public var label: String?
    public var note: String?
    public var startedAt: String
    public var endedAt: String
    public var client: String
    public var location: CaptureLocation?
    public var settings: VideoSettings
    public var takes: [VideoTake]
    public var events: [VideoEvent]?

    /// The manifest as it is sent: keys sorted, so a repeat is byte for byte the same.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

/// A claim on one running upload task, kept in the session's record so that
/// after a relaunch the task the system still holds is recognised, never sent twice.
public struct VideoUploadClaim: Codable, Sendable, Equatable {
    /// The upload session's identifier.
    public var session: String
    public var task: Int
    /// `take/<n>` or `manifest`.
    public var step: String
    /// The manifest's body file, removed when the claim ends.
    public var body: String?
    public var since: Date
    /// A retry waiting out its backoff: the system starts the task no earlier.
    public var notBefore: Date?
}

/// Why the service will never accept a session as it is.
public struct VideoRefusal: Codable, Sendable, Equatable {
    public var reason: String
    /// A sentence the owner reads.
    public var message: String
}

/// How far delivery has got. Written after every answer.
public struct VideoDeliveryState: Codable, Sendable, Equatable {
    /// Takes the service answered 201 or 200 for.
    public var storedTakes: [Int] = []
    public var attempts = 0
    public var lastError: String?
    public var claim: VideoUploadClaim?
    public var refusal: VideoRefusal?
    /// When the manifest answered 200, or the mini said it already held the finished session. Nil until then.
    public var deliveredAt: Date?
    /// The mini already held this session, complete, with other details: a tag or note changed after it answered 200.
    public var lateChange = false
    /// Answers of "arrived damaged" in a row; three in a row refuse the session.
    public var damaged = 0
}

public struct VideoSessionRecord: Codable, Sendable, Equatable, Identifiable {
    public enum Phase: String, Codable, Sendable { case recording, saved }

    public var sessionId: String
    /// Chosen after Stop, if at all.
    public var label: String?
    public var note: String?
    public var startedAt: String
    /// Set when the session ends (Stop or recovery); nil while recording.
    public var endedAt: String?
    public var client: String
    public var location: CaptureLocation?
    public var settings: VideoSettings
    public var takes: [VideoTake] = []
    public var events: [VideoEvent] = []
    public var phase: Phase = .recording
    public var delivery = VideoDeliveryState()

    public var id: String { sessionId }

    /// The wire manifest; nil while the session is still recording.
    public var manifest: VideoSessionManifest? {
        guard let endedAt else { return nil }
        let trimmed = note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return VideoSessionManifest(
            schema: VideoSessionManifest.schema, sessionId: sessionId, label: label,
            note: trimmed.isEmpty ? nil : String(trimmed.prefix(VideoRules.noteLimit)), startedAt: startedAt, endedAt: endedAt,
            client: client, location: location, settings: settings, takes: takes.sorted { $0.index < $1.index },
            events: events.isEmpty ? nil : events)
    }

    public var startedDate: Date? { VideoRules.date(startedAt) }
    public var totalBytes: Int64 { takes.reduce(0) { $0 + $1.bytes } }
    public var recordedSeconds: Double { takes.reduce(0) { $0 + $1.durationSeconds } }
    /// Time between the first start and the end that no take covers, for "N min missed".
    public var missedSeconds: Double {
        guard let start = startedDate, let end = endedAt.flatMap(VideoRules.date) else { return 0 }
        return max(0, end.timeIntervalSince(start) - recordedSeconds)
    }
    public var isDelivered: Bool { delivery.deliveredAt != nil }
    /// Nothing the service confirmed: deleting it would lose footage.
    public var isUndelivered: Bool { !isDelivered }
    /// The label and the note can change until the service confirms the session; after that they are closed here.
    public var canEdit: Bool { phase == .saved && !isDelivered }
}

/// How the owner sees a session.
public enum VideoWaiting: Equatable, Sendable {
    /// No pairing on this device: sessions are recorded and wait.
    case notPaired
    /// The service did not accept this device's pairing.
    case pairingRefused
    /// An upload failed; it is tried again. The sentence says why.
    case retrying(String)
    /// An upload is queued but the phone is not on Wi-Fi.
    case wifi

    public var text: String {
        switch self {
        case .notPaired: "Pair this iPhone to send"
        case .pairingRefused: "Pairing not accepted"
        case .retrying: "Waiting to try again"
        case .wifi: "Waiting for Wi-Fi"
        }
    }

    /// A longer line under the status, when there is one.
    public var detail: String? {
        switch self {
        case .notPaired: "This iPhone is not paired with your mini yet, so the session waits here."
        case .pairingRefused: "Your mini did not accept this iPhone's pairing. Pair it again in Settings."
        case .retrying(let why): why
        case .wifi: nil
        }
    }
}

public enum VideoSessionState: Equatable, Sendable {
    case recording
    /// Stopped and safe; delivery has not started.
    case saved
    case waiting(VideoWaiting)
    /// The share of all bytes the mini has, 0 to 0.99.
    case sending(Double)
    case sent
    case refused(String)
}

extension VideoSessionRecord {
    /// - Parameters:
    ///   - paired: whether this device holds a pairing.
    ///   - paused: the service refused the pairing; nothing is sent until the owner is back.
    ///   - progress: the share of all bytes sent, when known.
    ///   - onWiFi: false when the phone has no Wi-Fi right now.
    public func state(paired: Bool, paused: Bool, progress: Double?, onWiFi: Bool = true, now: Date = Date()) -> VideoSessionState {
        if phase == .recording { return .recording }
        if let refusal = delivery.refusal { return .refused(refusal.message) }
        if isDelivered { return .sent }
        if !paired { return .waiting(.notPaired) }
        if paused { return .waiting(.pairingRefused) }
        if let claim = delivery.claim {
            if let notBefore = claim.notBefore, notBefore > now, let why = delivery.lastError { return .waiting(.retrying(why)) }
            let share = min(max(progress ?? shareStored, 0), 0.99)
            if share == 0, !onWiFi { return .waiting(.wifi) }
            return .sending(share)
        }
        if let why = delivery.lastError { return .waiting(.retrying(why)) }
        return .saved
    }

    /// The share of bytes already stored by the service, from takes confirmed so far.
    var shareStored: Double {
        let total = totalBytes
        guard total > 0 else { return 0 }
        let stored = takes.filter { delivery.storedTakes.contains($0.index) }.reduce(Int64(0)) { $0 + $1.bytes }
        return Double(stored) / Double(total)
    }
}

/// A session as a list shows it, in the words the frames use.
public struct VideoSessionRow: Identifiable, Equatable, Sendable {
    public let id: String
    /// `Tennis · 1 h 2 min`
    public let title: String
    /// `Today, 16:02 · 2.8 GB`
    public let detail: String
    public let state: VideoSessionState
    /// The tag or note was changed after the mini had the finished session, and did not reach it.
    public let lateChange: Bool

    /// `Sending 41%`, `Waiting for Wi-Fi`, `Sent · kept 30 days`.
    public var status: String {
        switch state {
        case .recording: "Recording"
        case .saved: "Saved · sends on Wi-Fi"
        case .waiting(let why): why.text
        case .sending(let share): "Sending \(Int((share * 100).rounded(.down)))%"
        case .sent: "Sent · kept \(Int(VideoSessionStore.retention / 86_400)) days"
        case .refused(let message): "Not sent: \(message)"
        }
    }
    /// A second line for what needs saying beyond the status.
    public var note: String? {
        if case .waiting(let why) = state { return why.detail }
        if case .sent = state, lateChange { return "Your later tag or note did not reach the mini. Add it in the session's thread." }
        return nil
    }
    public var progress: Double? { if case .sending(let share) = state { share } else { nil } }
    public var isWarning: Bool {
        switch state {
        case .refused: true
        case .waiting(let why): why != .wifi
        default: false
        }
    }
    /// Only a refused session is sent again by the owner's tap; the rest go by themselves.
    public var canRetry: Bool { if case .refused = state { true } else { false } }
    public var isUndelivered: Bool { if case .sent = state { false } else { true } }

    public static func list(_ records: [VideoSessionRecord], paired: Bool, paused: Bool, progress: [String: Double] = [:],
                            onWiFi: Bool = true, now: Date = Date(), calendar: Calendar = .current,
                            locale: Locale = .current) -> [VideoSessionRow] {
        records.sorted { $0.startedAt > $1.startedAt }.map { record in
            let length = record.phase == .recording ? nil : VideoRules.durationText(record.recordedSeconds)
            let title = ([record.label.map(VideoRules.labelTitle) ?? "Video session", length] as [String?]).compactMap { $0 }.joined(separator: " · ")
            let when = record.startedDate.map { VideoRules.whenText($0, now: now, calendar: calendar, locale: locale) }
            let detail = ([when, VideoRules.sizeText(record.totalBytes)] as [String?]).compactMap { $0 }.joined(separator: " · ")
            return VideoSessionRow(id: record.id, title: title, detail: detail,
                                   state: record.state(paired: paired, paused: paused, progress: progress[record.id],
                                                       onWiFi: onWiFi, now: now),
                                   lateChange: record.delivery.lateChange)
        }
    }
}

/// The small pure rules: labels, rates, room, and how numbers read.
public enum VideoRules {
    public static let labels = ["tennis", "lifting", "swim", "other"]
    public static let noteLimit = 20_000
    /// The one default, and the slower rate a phone that runs hot can be set to.
    public static let defaultFps = 60
    public static let reducedFps = 30
    /// What the built-in microphone's sound adds to an hour, for the size estimate.
    public static let audioBitRate = 64_000

    public static func isValidLabel(_ label: String) -> Bool {
        label.range(of: "^[a-z0-9-]{1,32}$", options: .regularExpression) != nil
    }

    public static func labelTitle(_ label: String) -> String { label.prefix(1).uppercased() + label.dropFirst() }

    /// The average video bit rate asked of the camera.
    public static func videoBitRate(fps: Int) -> Int { fps >= 60 ? 6_000_000 : 4_000_000 }

    public static func bytesPerHour(fps: Int) -> Int64 {
        Int64((videoBitRate(fps: fps) + audioBitRate) / 8 * 3600)
    }

    /// Hours of recording the free space holds, keeping the last gigabyte untouched.
    public static func hoursOfRoom(freeBytes: Int64, fps: Int) -> Double {
        let usable = max(0, freeBytes - VideoSessionStore.stopBelowFreeBytes)
        return Double(usable) / Double(bytesPerHour(fps: fps))
    }

    /// `Room for 21 h`, `Room for 40 min`, `No room`.
    public static func roomText(freeBytes: Int64, fps: Int) -> String {
        let hours = hoursOfRoom(freeBytes: freeBytes, fps: fps)
        if hours >= 1 { return "Room for \(Int(hours.rounded(.down))) h" }
        let minutes = Int((hours * 60).rounded(.down))
        return minutes >= 1 ? "Room for \(minutes) min" : "No room"
    }

    /// `1 h 2 min`, `48 min`, `2 h`, `40 s`.
    public static func durationText(_ seconds: Double) -> String {
        let seconds = seconds.isFinite ? max(0, seconds) : 0
        if seconds < 60 { return "\(Int(seconds.rounded(.down))) s" }
        let minutes = Int((seconds / 60).rounded())
        let (hours, rest) = (minutes / 60, minutes % 60)
        if hours == 0 { return "\(rest) min" }
        return rest == 0 ? "\(hours) h" : "\(hours) h \(rest) min"
    }

    /// `00:41:10`, as the recording screen counts.
    public static func clockText(_ seconds: Double) -> String {
        let whole = Int((seconds.isFinite ? max(0, seconds) : 0).rounded(.down))
        return String(format: "%02d:%02d:%02d", whole / 3600, whole / 60 % 60, whole % 60)
    }

    /// `2.8 GB`, `310 MB`, `12 KB`: decimal units, as the phone's own Storage page counts.
    public static func sizeText(_ bytes: Int64) -> String {
        let value = Double(max(0, bytes))
        if value >= 1e9 { return String(format: "%.1f GB", value / 1e9) }
        if value >= 1e6 { return "\(Int((value / 1e6).rounded())) MB" }
        return "\(Int((value / 1e3).rounded())) KB"
    }

    /// `one take`, `2 takes`.
    public static func takesText(_ count: Int) -> String {
        count == 1 ? "one take" : count == 2 ? "two takes" : "\(count) takes"
    }

    /// `Today, 16:02`, `Yesterday`, `Sun, Dec 20`.
    public static func whenText(_ date: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            let time = DateFormatter()
            time.calendar = calendar
            // A formatter does not take its calendar's time zone; without this the time is the machine's.
            time.timeZone = calendar.timeZone
            time.locale = locale
            time.timeStyle = .short
            time.dateStyle = .none
            return "Today, " + time.string(from: date)
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        let day = DateFormatter()
        day.calendar = calendar
        day.timeZone = calendar.timeZone
        day.locale = locale
        day.setLocalizedDateFormatFromTemplate("EEEdMMM")
        return day.string(from: date)
    }

    /// Where video goes: the pairing's capture address with its last path
    /// component replaced, so `…/device/capture` becomes `…/device/video`.
    public static func videoBase(captureURL: URL) -> URL? {
        guard var parts = URLComponents(url: captureURL, resolvingAgainstBaseURL: false) else { return nil }
        var path = parts.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !path.isEmpty else { return nil }
        path[path.count - 1] = "video"
        parts.path = "/" + path.joined(separator: "/")
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }

    /// A new session's identifier: a UUID without dashes, lowercase.
    public static func newSessionId() -> String {
        UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
    }

    public static func isValidSessionId(_ id: String) -> Bool {
        id.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil
    }

    public static func iso(_ date: Date) -> String { CaptureTime.iso(milliseconds: CaptureTime.milliseconds(date)) }

    public static func date(_ iso: String) -> Date? {
        try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(iso)
    }
}
