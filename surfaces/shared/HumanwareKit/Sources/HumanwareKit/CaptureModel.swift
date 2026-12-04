import Foundation

/// The primary content of a queued capture. Byte payloads (audio, files) live
/// in a file beside the record; only their original file name is kept here.
public enum CapturePayload: Sendable, Equatable {
    case audio(fileName: String)
    case dictation(String)
    case file(fileName: String)
    case link(URL)
    case note(String)

    public var kind: CaptureKind {
        switch self {
        case .audio: .audio
        case .dictation: .dictation
        case .file: .file
        case .link: .link
        case .note: .note
        }
    }
}

/// The capture kinds as the client knows them. The service further splits
/// `file` into photo or document by sniffing the bytes.
public enum CaptureKind: String, Codable, Sendable {
    case audio, dictation, file, link, note
}

public struct CaptureLocation: Codable, Sendable, Equatable {
    public var latitude: Double
    public var longitude: Double
    public var city: String?
    public var state: String?
    public var name: String?

    public init(latitude: Double, longitude: Double, city: String? = nil, state: String? = nil, name: String? = nil) {
        self.latitude = latitude
        self.longitude = longitude
        self.city = city
        self.state = state
        self.name = name
    }
}

/// The sending device. Values are trimmed and clamped to the service's
/// 100-character limit so a long device name never makes a capture unsendable.
public struct CaptureDevice: Codable, Sendable, Equatable {
    public var name: String
    public var model: String

    public init(name: String, model: String) {
        self.name = Self.clamp(name)
        self.model = Self.clamp(model)
    }

    static func clamp(_ value: String) -> String {
        String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
    }
}

public enum CaptureError: Error, Sendable, Equatable {
    /// The device has no capture credential (or it was removed).
    case notEnrolled
    /// The draft can never be sent, for example empty text or a non-http link.
    case invalidDraft(String)
    /// No queued record has this id.
    case notFound(UUID)
}

/// What a caller hands to `CaptureQueue.enqueue`. Recordings do not come
/// through here: the queue adopts them by file (`CaptureQueue.adopt`).
public struct CaptureDraft: Sendable {
    public enum Content: Sendable, Equatable {
        case dictation(String)
        case file(Data, fileName: String)
        case link(URL)
        case note(String)
    }

    public var content: Content
    /// The owner's comment; only sent with `file` or `link`.
    public var note: String?
    /// Target inbox such as `life` or `works`; nil means the default inbox.
    public var context: String?
    public var location: CaptureLocation?
    public var capturedAt: Date

    public init(_ content: Content, note: String? = nil, context: String? = nil,
                location: CaptureLocation? = nil, capturedAt: Date = Date()) {
        self.content = content
        self.note = note
        self.context = context
        self.location = location
        self.capturedAt = capturedAt
    }
}

/// The durable queue record. Everything the service hashes into its capture id
/// (kind, device, `capturedAt`, content) is frozen here at enqueue, so every
/// attempt sends identical bytes and a re-send is recognized as a duplicate.
public struct QueuedCapture: Codable, Sendable, Identifiable, Equatable {
    public enum State: Codable, Sendable, Equatable {
        case pending
        /// The service will never accept this item; kept so the owner can see why.
        case rejected(reason: String, message: String?)
        /// The service confirmed it; kept as a backup for `CaptureQueue.retention`.
        case delivered(at: Date, captureId: String?)
    }

    public let id: UUID
    /// `<capturedAt ms, 15 digits>-<uuid>`: the file stem and the delivery order.
    public let sequenceKey: String
    /// The exact ISO 8601 string sent on every attempt (UTC, milliseconds).
    public let capturedAt: String
    public let device: CaptureDevice
    public let client: String
    public let payload: CapturePayload
    public let note: String?
    /// Name of the payload file beside the record, for audio and file captures.
    public let payloadFile: String?
    public let context: String?
    public let location: CaptureLocation?
    /// For a recording: its duration and any interruption, for display only.
    public let recording: RecordingSummary?
    public var attempts: Int
    public var lastError: String?
    public var state: State
    /// The upload carrying this item now, if any; only the queue sets it.
    public internal(set) var upload: UploadClaim?

    public var kind: CaptureKind { payload.kind }
    public var text: String? {
        switch payload {
        case .dictation(let text), .note(let text): text
        default: nil
        }
    }
    public var url: URL? {
        if case .link(let url) = payload { return url }
        return nil
    }
    public var fileName: String? {
        switch payload {
        case .audio(let name), .file(let name): name
        default: nil
        }
    }
    var recordFile: String { sequenceKey + ".json" }

    init(id: UUID, sequenceKey: String, capturedAt: String, device: CaptureDevice, client: String,
         payload: CapturePayload, note: String?, payloadFile: String?, context: String?,
         location: CaptureLocation?, recording: RecordingSummary?) {
        self.id = id
        self.sequenceKey = sequenceKey
        self.capturedAt = capturedAt
        self.device = device
        self.client = client
        self.payload = payload
        self.note = note
        self.payloadFile = payloadFile
        self.context = context
        self.location = location
        self.recording = recording
        self.attempts = 0
        self.lastError = nil
        self.state = .pending
        self.upload = nil
    }

    // The record is stored flat (kind plus text/url/fileName) so it stays
    // readable on disk and by tools outside Swift.
    private enum CodingKeys: String, CodingKey {
        case id, sequenceKey, capturedAt, device, client, kind, text, url, fileName, note,
             payloadFile, context, location, recording, attempts, lastError, state, upload
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        sequenceKey = try c.decode(String.self, forKey: .sequenceKey)
        capturedAt = try c.decode(String.self, forKey: .capturedAt)
        device = try c.decode(CaptureDevice.self, forKey: .device)
        client = try c.decode(String.self, forKey: .client)
        switch try c.decode(CaptureKind.self, forKey: .kind) {
        case .audio: payload = .audio(fileName: try c.decode(String.self, forKey: .fileName))
        case .dictation: payload = .dictation(try c.decode(String.self, forKey: .text))
        case .file: payload = .file(fileName: try c.decode(String.self, forKey: .fileName))
        case .link: payload = .link(try c.decode(URL.self, forKey: .url))
        case .note: payload = .note(try c.decode(String.self, forKey: .text))
        }
        note = try c.decodeIfPresent(String.self, forKey: .note)
        payloadFile = try c.decodeIfPresent(String.self, forKey: .payloadFile)
        context = try c.decodeIfPresent(String.self, forKey: .context)
        location = try c.decodeIfPresent(CaptureLocation.self, forKey: .location)
        recording = try c.decodeIfPresent(RecordingSummary.self, forKey: .recording)
        attempts = try c.decode(Int.self, forKey: .attempts)
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
        state = try c.decode(State.self, forKey: .state)
        upload = try c.decodeIfPresent(UploadClaim.self, forKey: .upload)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(sequenceKey, forKey: .sequenceKey)
        try c.encode(capturedAt, forKey: .capturedAt)
        try c.encode(device, forKey: .device)
        try c.encode(client, forKey: .client)
        try c.encode(kind, forKey: .kind)
        try c.encodeIfPresent(text, forKey: .text)
        try c.encodeIfPresent(url, forKey: .url)
        try c.encodeIfPresent(fileName, forKey: .fileName)
        try c.encodeIfPresent(note, forKey: .note)
        try c.encodeIfPresent(payloadFile, forKey: .payloadFile)
        try c.encodeIfPresent(context, forKey: .context)
        try c.encodeIfPresent(location, forKey: .location)
        try c.encodeIfPresent(recording, forKey: .recording)
        try c.encode(attempts, forKey: .attempts)
        try c.encodeIfPresent(lastError, forKey: .lastError)
        try c.encode(state, forKey: .state)
        try c.encodeIfPresent(upload, forKey: .upload)
    }
}

/// One upload task carrying a queued item: which session holds it, the
/// task's identifier there, and the multipart body file it reads, in the
/// queue's `uploads/` directory.
public struct UploadClaim: Codable, Sendable, Equatable {
    public let session: String
    public let task: Int
    public let body: String
    public let since: Date
    /// A retry's backoff: the system starts the task no earlier than this.
    public let notBefore: Date?
}

/// Millisecond timestamps for record names and the wire `capturedAt`, built
/// from an integer so the string and the file name can never disagree.
enum CaptureTime {
    static func milliseconds(_ date: Date) -> Int64 {
        max(0, Int64((date.timeIntervalSince1970 * 1000).rounded(.down)))
    }

    /// `2026-11-06T16:03:12.345Z`
    static func iso(milliseconds ms: Int64) -> String {
        let whole = Date(timeIntervalSince1970: TimeInterval(ms / 1000))
        let seconds = whole.formatted(Date.ISO8601FormatStyle()) // ends in "Z"
        let fraction = String(ms % 1000)
        return seconds.dropLast() + "." + String(repeating: "0", count: 3 - fraction.count) + fraction + "Z"
    }

    static func sequencePrefix(milliseconds ms: Int64) -> String {
        let digits = String(ms)
        return String(repeating: "0", count: max(0, 15 - digits.count)) + digits
    }
}
