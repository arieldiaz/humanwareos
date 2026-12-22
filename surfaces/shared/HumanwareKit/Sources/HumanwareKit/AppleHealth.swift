import Foundation

/// The Apple Health document the phone sends: what HealthKit holds for the last
/// two weeks, as HealthKit gave it. It carries no arithmetic beyond what HealthKit
/// itself does (a daily sum with its sources de-duplicated): `ops/health/apple_health.py`
/// turns it into events and does every sum, so a number is never computed in two places.
///
/// It travels as an ordinary capture (one `file` part, context `health`) through the
/// durable queue, so it needs no endpoint and no credential of its own. This type has
/// no HealthKit in it, so its shape and encoding are tested on macOS.
public struct AppleHealthDocument: Codable, Sendable, Equatable {
    public static let schema = "humanware.apple-health/1"
    /// The capture context capture intake hands to the importer instead of an agent.
    public static let context = "health"
    public static let fileName = "apple-health.json"

    public var schema: String
    /// When the phone read HealthKit, in UTC.
    public var generatedAt: String
    /// The phone's time zone, which decided every `day` below.
    public var timeZone: String
    /// The first and last local day the read covered. A night of sleep that ended before `fromDay` was cut by the window.
    public var fromDay: String
    public var toDay: String
    public var days: [Day]
    public var weights: [Weight]
    public var bodyFat: [BodyFat]
    public var bloodPressure: [BloodPressure]
    public var sleep: [SleepSample]
    public var workouts: [Workout]

    public init(generatedAt: String, timeZone: String, fromDay: String, toDay: String, days: [Day] = [], weights: [Weight] = [],
                bodyFat: [BodyFat] = [], bloodPressure: [BloodPressure] = [], sleep: [SleepSample] = [], workouts: [Workout] = []) {
        schema = Self.schema
        self.generatedAt = generatedAt
        self.timeZone = timeZone
        self.fromDay = fromDay
        self.toDay = toDay
        self.days = days
        self.weights = weights
        self.bodyFat = bodyFat
        self.bloodPressure = bloodPressure
        self.sleep = sleep
        self.workouts = workouts
    }

    /// One local day's sums. HealthKit de-duplicates the apps that wrote energy and steps; a missing number means no samples, never zero.
    public struct Day: Codable, Sendable, Equatable {
        public var day: String
        public var activeKcal: Double?
        public var restingKcal: Double?
        public var steps: Double?

        public init(day: String, activeKcal: Double? = nil, restingKcal: Double? = nil, steps: Double? = nil) {
            self.day = day
            self.activeKcal = activeKcal
            self.restingKcal = restingKcal
            self.steps = steps
        }
    }

    /// A body-mass sample. `id` is the sample's UUID, `via` the app or device that wrote it.
    public struct Weight: Codable, Sendable, Equatable {
        public var id: String
        public var at: String
        public var kg: Double
        public var via: String

        public init(id: String, at: String, kg: Double, via: String) {
            self.id = id; self.at = at; self.kg = kg; self.via = via
        }
    }

    /// Body fat as HealthKit holds it: a fraction of one (0.187 is 18.7 percent).
    public struct BodyFat: Codable, Sendable, Equatable {
        public var id: String
        public var at: String
        public var fraction: Double
        public var via: String

        public init(id: String, at: String, fraction: Double, via: String) {
            self.id = id; self.at = at; self.fraction = fraction; self.via = via
        }
    }

    /// A reading: `id` is the blood-pressure correlation's UUID.
    public struct BloodPressure: Codable, Sendable, Equatable {
        public var id: String
        public var at: String
        public var systolic: Double
        public var diastolic: Double
        public var via: String

        public init(id: String, at: String, systolic: Double, diastolic: Double, via: String) {
            self.id = id; self.at = at; self.systolic = systolic; self.diastolic = diastolic; self.via = via
        }
    }

    /// One interval of a sleep stage. The importer makes nights out of these.
    public struct SleepSample: Codable, Sendable, Equatable {
        public enum Stage: String, Codable, Sendable {
            case inBed, awake, asleep, core, deep, rem
        }

        public var start: String
        public var end: String
        public var stage: Stage
        public var via: String

        public init(start: String, end: String, stage: Stage, via: String) {
            self.start = start; self.end = end; self.stage = stage; self.via = via
        }
    }

    public struct Workout: Codable, Sendable, Equatable {
        public var id: String
        public var at: String
        public var activity: String
        public var durationSeconds: Double
        public var activeKcal: Double?
        public var meters: Double?
        public var via: String

        public init(id: String, at: String, activity: String, durationSeconds: Double, activeKcal: Double? = nil, meters: Double? = nil, via: String) {
            self.id = id; self.at = at; self.activity = activity; self.durationSeconds = durationSeconds
            self.activeKcal = activeKcal; self.meters = meters; self.via = via
        }
    }

    /// How many samples it holds: days with data, readings, sleep intervals and workouts.
    public var sampleCount: Int {
        days.count + weights.count + bodyFat.count + bloodPressure.count + sleep.count + workouts.count
    }

    /// The bytes that are queued: sorted keys, so the same read is the same file.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    /// An instant as the importer reads it: ISO 8601, UTC, whole seconds.
    public static func timestamp(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle())
    }
}

/// The days Apple Health is read for: today and the thirteen before it, by the phone's calendar.
public struct HealthWindow: Sendable, Equatable {
    public static let days = 14

    public let now: Date
    public let calendar: Calendar
    /// Midnight at the start of the first day.
    public let start: Date
    /// Sleep is read from a day earlier, so a night that ended on the first day is read whole.
    public let sleepStart: Date

    public init(now: Date, calendar: Calendar = .current, days: Int = HealthWindow.days) {
        self.now = now
        self.calendar = calendar
        let today = calendar.startOfDay(for: now)
        start = calendar.date(byAdding: .day, value: -(days - 1), to: today) ?? today
        sleepStart = calendar.date(byAdding: .day, value: -1, to: start) ?? start
    }

    /// `YYYY-MM-DD` in the window's calendar.
    public func day(_ date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    public var fromDay: String { day(start) }
    public var toDay: String { day(now) }

    /// A document for this window, with what was read filled in by the caller.
    public func document(days: [AppleHealthDocument.Day] = [], weights: [AppleHealthDocument.Weight] = [], bodyFat: [AppleHealthDocument.BodyFat] = [],
                         bloodPressure: [AppleHealthDocument.BloodPressure] = [], sleep: [AppleHealthDocument.SleepSample] = [],
                         workouts: [AppleHealthDocument.Workout] = []) -> AppleHealthDocument {
        AppleHealthDocument(generatedAt: AppleHealthDocument.timestamp(now), timeZone: calendar.timeZone.identifier, fromDay: fromDay, toDay: toDay,
                            days: days, weights: weights, bodyFat: bodyFat, bloodPressure: bloodPressure, sleep: sleep, workouts: workouts)
    }
}

/// What the phone knows about its own Apple Health syncing. iOS never says whether read
/// access was granted, so this holds only that the app asked and what it last sent.
public struct HealthSyncState: Codable, Sendable, Equatable {
    /// More than this since the last send (or the last read that found nothing) and the app, coming forward, reads again.
    public static let interval: TimeInterval = 30 * 60

    public var askedAt: Date?
    public var lastSentAt: Date?
    public var lastSampleCount: Int?
    /// The last read, sent or not, so a phone with nothing to send does not read on every foreground.
    public var lastReadAt: Date?
    public var lastError: String?

    public init(askedAt: Date? = nil, lastSentAt: Date? = nil, lastSampleCount: Int? = nil, lastReadAt: Date? = nil, lastError: String? = nil) {
        self.askedAt = askedAt
        self.lastSentAt = lastSentAt
        self.lastSampleCount = lastSampleCount
        self.lastReadAt = lastReadAt
        self.lastError = lastError
    }

    public enum Phase: Sendable, Equatable {
        case notAsked
        case askedNothingSent
        case sent(samples: Int, at: Date)
    }

    public var phase: Phase {
        guard askedAt != nil else { return .notAsked }
        guard let at = lastSentAt else { return .askedNothingSent }
        return .sent(samples: lastSampleCount ?? 0, at: at)
    }

    /// Whether coming forward should read now. Never before the permission was asked: reading first would only find nothing.
    public func isDue(now: Date) -> Bool {
        guard askedAt != nil else { return false }
        guard let last = [lastSentAt, lastReadAt].compactMap({ $0 }).max() else { return true }
        return now.timeIntervalSince(last) > Self.interval
    }

    public static func load(from file: URL) -> HealthSyncState {
        guard let data = try? Data(contentsOf: file), let state = try? decoder.decode(HealthSyncState.self, from: data) else { return HealthSyncState() }
        return state
    }

    public func save(to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.encoder.encode(self).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

public enum HealthSyncError: Error, Sendable, Equatable {
    /// Apple Health does not exist here (an iPad, a Mac, a package test).
    case unavailable
    /// The permission has not been asked for, so there is nothing to read.
    case notAsked
}

/// Reads Apple Health. The phone's implementation uses HealthKit; tests use a fake.
public protocol HealthReading: Sendable {
    var isAvailable: Bool { get }
    /// Shows the system's read permission sheet. It returns when the sheet is dismissed, whatever was chosen.
    func requestAccess() async throws
    func read(window: HealthWindow) async throws -> AppleHealthDocument
}

/// The reader where Apple Health does not exist.
public struct UnavailableHealthReader: HealthReading {
    public init() {}
    public var isAvailable: Bool { false }
    public func requestAccess() async throws { throw HealthSyncError.unavailable }
    public func read(window: HealthWindow) async throws -> AppleHealthDocument { throw HealthSyncError.unavailable }
}

/// Reads Apple Health and queues what it found as one capture (context `health`), at most one run at a time.
/// Delivery is the queue's: this only makes the capture durable, so it is on the phone before anything is sent.
public actor HealthSyncer {
    private let reader: any HealthReading
    private let queue: CaptureQueue
    private let stateFile: URL
    private let calendar: Calendar
    private let now: @Sendable () -> Date
    private var current: HealthSyncState
    private var running = false

    public init(reader: any HealthReading, queue: CaptureQueue, stateFile: URL, calendar: Calendar = .current,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.reader = reader
        self.queue = queue
        self.stateFile = stateFile
        self.calendar = calendar
        self.now = now
        current = HealthSyncState.load(from: stateFile)
    }

    public var state: HealthSyncState { current }
    public nonisolated var isAvailable: Bool { reader.isAvailable }

    /// Asks for the read permission. That it was asked is recorded; what was answered is not knowable.
    public func connect() async throws {
        try await reader.requestAccess()
        current.askedAt = now()
        try current.save(to: stateFile)
    }

    /// Reads and queues when the permission was asked and the last read was more than half an hour ago.
    /// Returns how many samples were queued, or nil when it was not time or a run was already under way.
    @discardableResult
    public func syncIfDue() async throws -> Int? {
        guard !running, current.isDue(now: now()) else { return nil }
        return try await syncNow()
    }

    /// Reads the last two weeks and queues them. Nothing is queued when Apple Health holds nothing for them,
    /// which is also what a refused permission looks like. Returns the number of samples queued.
    @discardableResult
    public func syncNow() async throws -> Int {
        guard current.askedAt != nil else { throw HealthSyncError.notAsked }
        guard !running else { return 0 }
        running = true
        defer { running = false }
        let started = now()
        do {
            let document = try await reader.read(window: HealthWindow(now: started, calendar: calendar))
            let count = document.sampleCount
            current.lastReadAt = started
            if count > 0 {
                try await queue.enqueue(CaptureDraft(.file(try document.encoded(), fileName: AppleHealthDocument.fileName),
                                                     context: AppleHealthDocument.context, capturedAt: started))
                current.lastSentAt = started
                current.lastSampleCount = count
            }
            current.lastError = nil
            try? current.save(to: stateFile)
            return count
        } catch {
            current.lastReadAt = started
            current.lastError = String(describing: error).prefix(200).description
            try? current.save(to: stateFile)
            throw error
        }
    }
}
