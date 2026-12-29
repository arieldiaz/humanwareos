import Foundation

/// The Apple Health document the phone sends: what HealthKit holds, as HealthKit gave it: the last
/// two weeks of daily rows, and every reading of the types a person measures on purpose, across all time. It carries no arithmetic beyond what HealthKit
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
    /// Every other quantity type, one row per local day (see `HealthTypes.dailyQuantities`). Added to `/1` as optional fields:
    /// an importer that does not know them ignores them, and a document without them still imports.
    public var metrics: [MetricDay]
    /// The sparse quantity types, one row per reading, across all time (see `HealthTypes.sparseQuantities`).
    public var samples: [Sample]
    /// Category types, one row per local day and value.
    public var categories: [CategoryDay]
    /// Electrocardiograms, states of mind and scored assessments, across all time.
    public var records: [Record]

    public init(generatedAt: String, timeZone: String, fromDay: String, toDay: String, days: [Day] = [], weights: [Weight] = [],
                bodyFat: [BodyFat] = [], bloodPressure: [BloodPressure] = [], sleep: [SleepSample] = [], workouts: [Workout] = [],
                metrics: [MetricDay] = [], samples: [Sample] = [], categories: [CategoryDay] = [], records: [Record] = []) {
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
        self.metrics = metrics
        self.samples = samples
        self.categories = categories
        self.records = records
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
        public var elapsedSeconds: Double?
        public var averageBpm: Double?
        /// End of interval in seconds from start, cumulative meters, optional interval bpm.
        public var track: [[Double]]?
        /// Every observation in this workout, including pauses: elapsed seconds, BPM.
        public var heartRates: [[Double]]?
        public var via: String

        public init(id: String, at: String, activity: String, durationSeconds: Double, activeKcal: Double? = nil, meters: Double? = nil, via: String) {
            self.id = id; self.at = at; self.activity = activity; self.durationSeconds = durationSeconds
            self.activeKcal = activeKcal; self.meters = meters; self.via = via
        }
    }

    /// One quantity type's numbers for one local day, as HealthKit's statistics gave them: `sum` for a cumulative type;
    /// `min`, `avg`, `max` and `last` (the most recent) for a discrete one. A number HealthKit did not give is absent.
    /// `type` is the HealthKit identifier less its prefix, and `unit` is the unit every number is in.
    public struct MetricDay: Codable, Sendable, Equatable {
        public var type: String
        public var day: String
        public var unit: String
        public var sum: Double?
        public var min: Double?
        public var avg: Double?
        public var max: Double?
        public var last: Double?

        public init(type: String, day: String, unit: String, sum: Double? = nil, min: Double? = nil, avg: Double? = nil, max: Double? = nil, last: Double? = nil) {
            self.type = type; self.day = day; self.unit = unit
            self.sum = sum; self.min = min; self.avg = avg; self.max = max; self.last = last
        }
    }

    /// One reading of a sparse quantity type. `id` is the sample's UUID, `via` the app or device that wrote it.
    public struct Sample: Codable, Sendable, Equatable {
        public var type: String
        public var id: String
        public var at: String
        public var unit: String
        public var value: Double
        public var via: String

        public init(type: String, id: String, at: String, unit: String, value: Double, via: String) {
            self.type = type; self.id = id; self.at = at; self.unit = unit; self.value = value; self.via = via
        }
    }

    /// One local day's samples of one category type with one value: how many, and for how many seconds in all.
    /// `value` is HealthKit's own number for the category value; its meaning is the type's.
    public struct CategoryDay: Codable, Sendable, Equatable {
        public var type: String
        public var day: String
        public var value: Int
        public var count: Int
        public var seconds: Double

        public init(type: String, day: String, value: Int, count: Int, seconds: Double) {
            self.type = type; self.day = day; self.value = value; self.count = count; self.seconds = seconds
        }
    }

    /// A record that is not a quantity or a category: a few numbers, HealthKit's own, under the names the reader gives them.
    public struct Record: Codable, Sendable, Equatable {
        public var type: String
        public var id: String
        public var at: String
        public var numbers: [String: Double]
        public var via: String

        public init(type: String, id: String, at: String, numbers: [String: Double], via: String) {
            self.type = type; self.id = id; self.at = at; self.numbers = numbers; self.via = via
        }
    }

    /// Split history at local day boundaries, keeping workouts with their start day.
    public func split(maxBytes: Int) throws -> [AppleHealthDocument] {
        if try encoded().count <= maxBytes { return [self] }
        let parser = ISO8601DateFormatter()
        let local = DateFormatter()
        local.locale = Locale(identifier: "en_US_POSIX")
        local.timeZone = TimeZone(identifier: timeZone)
        local.dateFormat = "yyyy-MM-dd"
        let starts = workouts.map { workout in
            parser.date(from: workout.at).map { local.string(from: $0) } ?? String(workout.at.prefix(10))
        }
        let all = Set(days.map(\.day) + metrics.map(\.day) + categories.map(\.day) + starts).sorted()
        guard all.count > 1 else { return [self] }
        let middle = all.count / 2
        func part(_ keep: ArraySlice<String>) -> AppleHealthDocument {
            let wanted = Set(keep)
            var copy = self
            copy.fromDay = keep.first ?? fromDay
            copy.toDay = keep.last ?? toDay
            copy.days = days.filter { wanted.contains($0.day) }
            copy.metrics = metrics.filter { wanted.contains($0.day) }
            copy.workouts = zip(starts, workouts).compactMap { wanted.contains($0.0) ? $0.1 : nil }
            copy.categories = categories.filter { wanted.contains($0.day) }
            return copy
        }
        return try part(all[..<middle]).split(maxBytes: maxBytes) + part(all[middle...]).split(maxBytes: maxBytes)
    }

    /// How many rows it holds: days with data, readings, sleep intervals, workouts and every other row.
    public var sampleCount: Int {
        days.count + weights.count + bodyFat.count + bloodPressure.count + sleep.count + workouts.count
            + metrics.count + samples.count + categories.count + records.count
    }

    /// How many kinds of measurement it carries, by name: the quantity, category and record types with any row,
    /// plus the ones that have their own arrays. What the Settings row shows, so an empty read is visible.
    public var metricCount: Int {
        Set(metrics.map(\.type) + samples.map(\.type) + categories.map(\.type) + records.map(\.type)).count
            + (days.isEmpty ? 0 : 1) + (weights.isEmpty ? 0 : 1) + (bodyFat.isEmpty ? 0 : 1) + (bloodPressure.isEmpty ? 0 : 1)
            + (sleep.isEmpty ? 0 : 1) + (workouts.isEmpty ? 0 : 1)
    }

    /// Keep sparse data and sleep together. If detailed workouts push an ordinary
    /// upload over the limit, send them separately using the history day splitter.
    func captureFiles(limit: Int) throws -> [Data] {
        let bytes = try encoded()
        if bytes.count <= limit { return [bytes] }
        guard !workouts.isEmpty else { throw HealthSyncError.tooLarge(bytes: bytes.count) }
        var base = self
        base.workouts = []
        let sessions = AppleHealthDocument(generatedAt: generatedAt, timeZone: timeZone, fromDay: fromDay,
                                           toDay: toDay, workouts: workouts)
        var files = try sessions.split(maxBytes: limit).map { try $0.encoded() }
        if base.sampleCount > 0 { files.insert(try base.encoded(), at: 0) }
        if let large = files.first(where: { $0.count > limit }) { throw HealthSyncError.tooLarge(bytes: large.count) }
        return files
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
                         workouts: [AppleHealthDocument.Workout] = [], metrics: [AppleHealthDocument.MetricDay] = [],
                         samples: [AppleHealthDocument.Sample] = [], categories: [AppleHealthDocument.CategoryDay] = [],
                         records: [AppleHealthDocument.Record] = []) -> AppleHealthDocument {
        AppleHealthDocument(generatedAt: AppleHealthDocument.timestamp(now), timeZone: calendar.timeZone.identifier, fromDay: fromDay, toDay: toDay,
                            days: days, weights: weights, bodyFat: bodyFat, bloodPressure: bloodPressure, sleep: sleep, workouts: workouts,
                            metrics: metrics, samples: samples, categories: categories, records: records)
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
    /// What the last sent document held, for the Settings row: how many kinds of measurement, and how many weigh-ins.
    public var lastMetricCount: Int?
    public var lastWeightCount: Int?
    /// The one-time send of every day Apple Health holds: the first day it covers, the last day queued so far (the cursor
    /// that makes it resumable), and when it finished. Each day is the instant it began, in the phone's calendar.
    public var historyFrom: Date?
    public var historyThrough: Date?
    public var historyDoneAt: Date?

    public init(askedAt: Date? = nil, lastSentAt: Date? = nil, lastSampleCount: Int? = nil, lastReadAt: Date? = nil, lastError: String? = nil,
                lastMetricCount: Int? = nil, lastWeightCount: Int? = nil,
                historyFrom: Date? = nil, historyThrough: Date? = nil, historyDoneAt: Date? = nil) {
        self.askedAt = askedAt
        self.lastSentAt = lastSentAt
        self.lastSampleCount = lastSampleCount
        self.lastReadAt = lastReadAt
        self.lastError = lastError
        self.lastMetricCount = lastMetricCount
        self.lastWeightCount = lastWeightCount
        self.historyFrom = historyFrom
        self.historyThrough = historyThrough
        self.historyDoneAt = historyDoneAt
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
    /// The document is larger than capture intake takes, so nothing was queued.
    case tooLarge(bytes: Int)
}

/// Reads Apple Health. The phone's implementation uses HealthKit; tests use a fake.
public protocol HealthReading: Sendable {
    var isAvailable: Bool { get }
    /// Shows the system's read permission sheet. It returns when the sheet is dismissed, whatever was chosen.
    func requestAccess() async throws
    /// Whether HealthKit would show its permission sheet now: true when a type has never been asked about, as after an update that reads more.
    func needsAccessRequest() async -> Bool
    func read(window: HealthWindow) async throws -> AppleHealthDocument
    /// The oldest day with a workout or daily reading, or nil when Apple Health holds none.
    func earliestSampleDate() async throws -> Date?
    /// Workouts and daily measurements (`days`, `metrics`, `categories`) for the days of the window, which may be any length and any time ago.
    func readHistory(window: HealthWindow) async throws -> AppleHealthDocument
}

/// The reader where Apple Health does not exist.
public struct UnavailableHealthReader: HealthReading {
    public init() {}
    public var isAvailable: Bool { false }
    public func requestAccess() async throws { throw HealthSyncError.unavailable }
    public func needsAccessRequest() async -> Bool { false }
    public func read(window: HealthWindow) async throws -> AppleHealthDocument { throw HealthSyncError.unavailable }
    public func earliestSampleDate() async throws -> Date? { throw HealthSyncError.unavailable }
    public func readHistory(window: HealthWindow) async throws -> AppleHealthDocument { throw HealthSyncError.unavailable }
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

    /// Capture intake takes a health document up to 4 MB. A larger one is refused here, in words, rather than held there.
    public static let maxBytes = 3_500_000

    /// Reads and queues when the permission was asked and the last read was more than half an hour ago, or when
    /// an update made HealthKit's permission sheet due again. Returns how many rows were queued, or nil when it
    /// was not time or a run was already under way.
    @discardableResult
    public func syncIfDue() async throws -> Int? {
        guard !running, current.askedAt != nil else { return nil }
        let due = current.isDue(now: now())
        guard due else {
            guard await reader.needsAccessRequest() else { return nil }
            return try await syncNow()
        }
        return try await syncNow()
    }

    /// Reads and queues what Apple Health holds. Nothing is queued when it holds nothing, which is also what a
    /// refused permission looks like; the counts of what was read are kept either way. If HealthKit says its
    /// permission sheet is due (the app now reads more than when it was last asked), the sheet is shown first.
    /// Returns the number of rows queued.
    @discardableResult
    public func syncNow() async throws -> Int {
        guard current.askedAt != nil else { throw HealthSyncError.notAsked }
        guard !running else { return 0 }
        running = true
        defer { running = false }
        let started = now()
        do {
            if await reader.needsAccessRequest() {
                try await reader.requestAccess()
                current.askedAt = started
            }
            let document = try await reader.read(window: HealthWindow(now: started, calendar: calendar))
            let count = document.sampleCount
            current.lastReadAt = started
            current.lastMetricCount = document.metricCount
            current.lastWeightCount = document.weights.count
            if count > 0 {
                for bytes in try document.captureFiles(limit: Self.maxBytes) {
                    try await queue.enqueue(CaptureDraft(.file(bytes, fileName: AppleHealthDocument.fileName),
                                                         context: AppleHealthDocument.context, capturedAt: started))
                }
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

    // MARK: - History

    /// Days in one history read, and the size each history document stays under: half of what capture intake takes.
    public static let historyChunkDays = 60
    public static let historyMaxBytes = 2_000_000

    /// Sends every day Apple Health holds as workouts and daily rows (`days`, `metrics`, `categories`), oldest first, in documents of at most
    /// `historyMaxBytes` through the same durable queue, and stops before today (the ordinary read has the last two weeks).
    /// It is resumable: the state keeps the last day queued, so a run that was cut off continues after it, and a day sent
    /// again changes nothing in the log. With `restart` it begins again from the first day, which is the only way to send
    /// a finished history a second time. Returns the number of documents queued by this call.
    @discardableResult
    public func syncHistory(restart: Bool = false, progress: @Sendable (HealthSyncState) -> Void = { _ in }) async throws -> Int {
        guard current.askedAt != nil else { throw HealthSyncError.notAsked }
        guard !running else { return 0 }
        running = true
        defer { running = false }
        if restart { current.historyFrom = nil; current.historyThrough = nil; current.historyDoneAt = nil }
        guard current.historyDoneAt == nil else { return 0 }
        let started = now()
        let today = calendar.startOfDay(for: started)
        func day(_ offset: Int, from date: Date) -> Date { calendar.date(byAdding: .day, value: offset, to: date) ?? date }
        do {
            if current.historyFrom == nil {
                guard let earliest = try await reader.earliestSampleDate() else {
                    current.historyDoneAt = started
                    try current.save(to: stateFile)
                    progress(current)
                    return 0
                }
                current.historyFrom = calendar.startOfDay(for: earliest)
            }
            var queued = 0
            var next = current.historyThrough.map { day(1, from: $0) } ?? current.historyFrom ?? today
            while next < today {
                try Task.checkCancellation()
                let last = min(day(Self.historyChunkDays - 1, from: next), day(-1, from: today))
                let window = HealthWindow(now: day(1, from: last).addingTimeInterval(-1), calendar: calendar,
                                          days: (calendar.dateComponents([.day], from: next, to: last).day ?? 0) + 1)
                for part in try await reader.readHistory(window: window).split(maxBytes: Self.historyMaxBytes) where part.sampleCount > 0 {
                    for bytes in try part.captureFiles(limit: Self.maxBytes) {
                        try await queue.enqueue(CaptureDraft(.file(bytes, fileName: AppleHealthDocument.fileName),
                                                             context: AppleHealthDocument.context, capturedAt: started))
                        queued += 1
                    }
                }
                current.historyThrough = last
                try current.save(to: stateFile)
                progress(current)
                next = day(1, from: last)
            }
            current.historyDoneAt = started
            current.lastError = nil
            try current.save(to: stateFile)
            progress(current)
            return queued
        } catch {
            current.lastError = String(describing: error).prefix(200).description
            try? current.save(to: stateFile)
            throw error
        }
    }
}
