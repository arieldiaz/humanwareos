import Foundation
import Testing
@testable import HumanwareKit
#if canImport(HealthKit)
import HealthKit
#endif

// Made-up samples only. These run on macOS with no HealthKit: they prove the document's shape and encoding, the
// window it covers, when the phone reads again, and that what it reads is queued as one capture marked `health`.
// They do not prove HealthKit's own answers, which only a phone can give.

private let newYork = TimeZone(identifier: "America/New_York")!
private func calendar(_ zone: TimeZone = newYork) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    return calendar
}
/// 2026-12-22 09:20 in New York.
private let morning = Date(timeIntervalSince1970: 1_797_949_200)

private func sample() -> AppleHealthDocument {
    HealthWindow(now: morning, calendar: calendar()).document(
        days: [.init(day: "2026-12-21", activeKcal: 512.5, restingKcal: 1710.25, steps: 8120), .init(day: "2026-12-22", steps: 900)],
        weights: [.init(id: "W-1", at: "2026-12-21T12:05:00Z", kg: 80.5, via: "Withings")],
        bodyFat: [.init(id: "F-1", at: "2026-12-21T12:05:00Z", fraction: 0.187, via: "Withings")],
        bloodPressure: [.init(id: "B-1", at: "2026-12-21T13:00:00Z", systolic: 121, diastolic: 79, via: "OMRON connect")],
        sleep: [.init(start: "2026-12-21T04:00:00Z", end: "2026-12-21T06:00:00Z", stage: .core, via: "Oura"),
                .init(start: "2026-12-21T06:00:00Z", end: "2026-12-21T06:30:00Z", stage: .inBed, via: "Oura")],
        workouts: [.init(id: "K-1", at: "2026-12-21T22:00:00Z", activity: "running", durationSeconds: 1800, activeKcal: 310, via: "Apple Watch")],
        metrics: [.init(type: "StepCount", day: "2026-12-21", unit: "count", sum: 8120),
                  .init(type: "HeartRate", day: "2026-12-21", unit: "count/min", min: 48, avg: 71.5, max: 162, last: 66),
                  .init(type: "OxygenSaturation", day: "2026-12-21", unit: "%", min: 0.94, avg: 0.965, max: 0.99, last: 0.97)],
        samples: [.init(type: "LeanBodyMass", id: "L-1", at: "2026-12-21T12:05:00Z", unit: "kg", value: 62.1, via: "Withings"),
                  .init(type: "BodyMassIndex", id: "M-1", at: "2026-12-21T12:05:00Z", unit: "count", value: 24.9, via: "Withings")],
        categories: [.init(type: "AppleStandHour", day: "2026-12-21", value: 0, count: 11, seconds: 39600),
                     .init(type: "MenstrualFlow", day: "2026-12-21", value: 2, count: 1, seconds: 86400)],
        records: [.init(type: "Electrocardiogram", id: "E-1", at: "2026-12-20T09:30:00Z",
                        numbers: ["classification": 1, "averageHeartRate": 68, "symptomsStatus": 1], via: "Apple Watch")])
}


@Suite struct AppleHealthDocumentTests {
    @Test func theDocumentIsTheShapeTheImporterReads() throws {
        let object = try #require(try JSONSerialization.jsonObject(with: sample().encoded()) as? [String: Any])
        #expect(Set(object.keys) == ["schema", "generatedAt", "timeZone", "fromDay", "toDay", "days", "weights", "bodyFat", "bloodPressure", "sleep", "workouts",
                                      "metrics", "samples", "categories", "records"])
        #expect(object["schema"] as? String == "humanware.apple-health/1")
        #expect(object["generatedAt"] as? String == "2026-12-22T14:20:00Z")
        #expect(object["timeZone"] as? String == "America/New_York")
        #expect((object["fromDay"] as? String, object["toDay"] as? String) == ("2026-12-09", "2026-12-22"))
        let days = try #require(object["days"] as? [[String: Any]])
        #expect(Set(days[0].keys) == ["day", "activeKcal", "restingKcal", "steps"])
        #expect(Set(days[1].keys) == ["day", "steps"], "a number HealthKit did not give is absent, never zero")
        let sleep = try #require((object["sleep"] as? [[String: Any]])?.first)
        #expect(sleep["stage"] as? String == "core")
        let workout = try #require((object["workouts"] as? [[String: Any]])?.first)
        #expect(Set(workout.keys) == ["id", "at", "activity", "durationSeconds", "activeKcal", "via"], "no distance when there was none")
        let metrics = try #require(object["metrics"] as? [[String: Any]])
        #expect(Set(metrics[0].keys) == ["type", "day", "unit", "sum"], "a cumulative type has a sum and no minimum")
        #expect(Set(metrics[1].keys) == ["type", "day", "unit", "min", "avg", "max", "last"], "a discrete type has no sum")
        let sample = try #require((object["samples"] as? [[String: Any]])?.first)
        #expect(Set(sample.keys) == ["type", "id", "at", "unit", "value", "via"])
        let category = try #require((object["categories"] as? [[String: Any]])?.first)
        #expect(Set(category.keys) == ["type", "day", "value", "count", "seconds"])
        let record = try #require((object["records"] as? [[String: Any]])?.first)
        #expect(Set(record.keys) == ["type", "id", "at", "numbers", "via"])
        let fat = try #require((object["bodyFat"] as? [[String: Any]])?.first)
        #expect(fat["fraction"] as? Double == 0.187, "the fraction HealthKit holds; the importer makes it percent")
    }

    @Test func theSameReadEncodesToTheSameBytesAndDecodesBack() throws {
        let document = sample()
        #expect(try document.encoded() == sample().encoded())
        #expect(try JSONDecoder().decode(AppleHealthDocument.self, from: document.encoded()) == document)
        let text = String(decoding: try document.encoded(), as: UTF8.self)
        #expect(text.hasPrefix(#"{"bloodPressure":"#), "keys are sorted")
        #expect(!text.contains("\\/"))
    }

    /// `ops/health/apple-health.fixture.json` is this document exactly as the app encodes it. The importer's own tests read the
    /// same file, so the two sides cannot drift apart. Regenerate with `HUMANWARE_WRITE_HEALTH_FIXTURE=1` and this filter.
    @Test func theCommittedFixtureIsExactlyWhatTheAppSends() throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("ops/health/apple-health.fixture.json")
        let bytes = try sample().encoded() + Data("\n".utf8)
        if ProcessInfo.processInfo.environment["HUMANWARE_WRITE_HEALTH_FIXTURE"] == "1" { try bytes.write(to: fixture) }
        #expect(try Data(contentsOf: fixture) == bytes)
    }

    @Test func samplesAreCountedAsTheyWillBeSent() {
        #expect(sample().sampleCount == 2 + 1 + 1 + 1 + 2 + 1 + 3 + 2 + 2 + 1)
        #expect(HealthWindow(now: morning, calendar: calendar()).document().sampleCount == 0)
    }

    @Test func theKindsOfMeasurementAreCountedByNameForTheSettingsRow() {
        // days, weights, bodyFat, bloodPressure, sleep, workouts: 6 kinds; 3 daily types, 2 sparse, 2 category, 1 record.
        #expect(sample().metricCount == 6 + 3 + 2 + 2 + 1)
        #expect(HealthWindow(now: morning, calendar: calendar()).document().metricCount == 0)
        var again = sample()
        again.metrics.append(.init(type: "StepCount", day: "2026-12-20", unit: "count", sum: 4000))
        #expect(again.metricCount == sample().metricCount, "a second day of the same type is not another kind")
    }
}

@Suite struct HealthWindowTests {
    @Test func itIsTodayAndTheThirteenDaysBeforeByThePhonesCalendar() {
        let window = HealthWindow(now: morning, calendar: calendar())
        #expect((window.fromDay, window.toDay) == ("2026-12-09", "2026-12-22"))
        #expect(window.day(window.sleepStart) == "2026-12-08", "sleep is read from a day earlier so the first night is whole")
        let midnight = calendar().dateComponents([.hour, .minute], from: window.start)
        #expect(midnight.hour == 0 && midnight.minute == 0)
    }

    @Test func theDayFollowsTheZoneThePhoneIsIn() {
        let tokyo = HealthWindow(now: morning, calendar: calendar(TimeZone(identifier: "Asia/Tokyo")!))
        #expect(tokyo.toDay == "2026-12-22")
        let late = Date(timeIntervalSince1970: 1_798_000_000) // 2026-12-23 04:26 UTC: still the 22nd in New York
        #expect(HealthWindow(now: late, calendar: calendar()).toDay == "2026-12-22")
        #expect(HealthWindow(now: late, calendar: calendar(TimeZone(identifier: "Asia/Tokyo")!)).toDay == "2026-12-23")
    }

    @Test func aWindowAcrossTheClocksChangingStillStartsAtMidnightAndCoversFourteenDays() {
        let spring = Date(timeIntervalSince1970: 1_773_000_000) // 2026-03-08, the day clocks moved forward in New York
        let window = HealthWindow(now: spring, calendar: calendar())
        #expect(window.fromDay == "2026-02-23")
        #expect(calendar().dateComponents([.day], from: window.start, to: calendar().startOfDay(for: spring)).day == 13)
    }
}

@Suite struct HealthSyncStateTests {
    private let asked = baseDate

    @Test func itNeverReadsBeforeThePermissionWasAsked() {
        #expect(HealthSyncState().phase == .notAsked)
        #expect(!HealthSyncState().isDue(now: baseDate))
    }

    @Test func itReadsWhenMoreThanHalfAnHourHasPassedSinceTheLastSendOrReadAndNotBefore() {
        var state = HealthSyncState(askedAt: asked)
        #expect(state.phase == .askedNothingSent)
        #expect(state.isDue(now: asked), "asked and never read")
        state.lastSentAt = asked
        state.lastSampleCount = 212
        #expect(state.phase == .sent(samples: 212, at: asked))
        #expect(!state.isDue(now: asked.addingTimeInterval(30 * 60)), "exactly thirty minutes is not more")
        #expect(state.isDue(now: asked.addingTimeInterval(30 * 60 + 1)))
        state.lastReadAt = asked.addingTimeInterval(40 * 60)
        #expect(!state.isDue(now: asked.addingTimeInterval(41 * 60)), "a read that found nothing counts too")
    }

    @Test func itSurvivesARestartPrivately() throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let file = dir.url.appendingPathComponent("health-sync.json")
        #expect(HealthSyncState.load(from: file) == HealthSyncState(), "no file is not asked")
        let state = HealthSyncState(askedAt: asked, lastSentAt: asked.addingTimeInterval(60), lastSampleCount: 7, lastReadAt: asked.addingTimeInterval(60), lastError: nil)
        try state.save(to: file)
        #expect(HealthSyncState.load(from: file).lastSampleCount == 7)
        #expect(HealthSyncState.load(from: file).askedAt?.timeIntervalSince1970 == asked.timeIntervalSince1970.rounded(.down))
        #expect(try #require(FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int) == 0o600)
        try Data("not json".utf8).write(to: file)
        #expect(HealthSyncState.load(from: file) == HealthSyncState(), "a damaged file is the same as none")
    }
}

/// A reader that answers from a script and counts its reads.
private final class FakeReader: HealthReading, @unchecked Sendable {
    private let lock = NSLock()
    private var asked = 0, reads = 0
    var document: AppleHealthDocument
    var failure: (any Error)?
    /// What HealthKit's `getRequestStatusForAuthorization` would say: true until the sheet has been shown.
    var needsAccess = false
    /// The oldest day with a sample, and the windows `readHistory` was asked for.
    var earliest: Date?
    private var windows: [HealthWindow] = []
    var historyWindows: [HealthWindow] { lock.withLock { windows } }
    var historyFailsOnCall: Int?

    init(_ document: AppleHealthDocument) { self.document = document }
    var isAvailable: Bool { true }
    var requests: Int { lock.withLock { asked } }
    var readCount: Int { lock.withLock { reads } }
    func requestAccess() async throws { lock.withLock { asked += 1; needsAccess = false } }
    func needsAccessRequest() async -> Bool { lock.withLock { needsAccess } }
    func earliestSampleDate() async throws -> Date? { earliest }
    /// A step count and a heart rate for each day of the window, so what is queued can be told by day.
    func readHistory(window: HealthWindow) async throws -> AppleHealthDocument {
        let call = lock.withLock { () -> Int in windows.append(window); return windows.count }
        if call == historyFailsOnCall { throw ReadFailed() }
        var days: [String] = []
        var date = window.start
        while date <= window.now {
            days.append(window.day(date))
            date = window.calendar.date(byAdding: .day, value: 1, to: date)!
        }
        return window.document(days: days.map { .init(day: $0, steps: 1000) },
                               metrics: days.map { .init(type: "HeartRate", day: $0, unit: "count/min", min: 48, avg: 70, max: 150, last: 66) })
    }
    func read(window: HealthWindow) async throws -> AppleHealthDocument {
        lock.withLock { reads += 1 }
        if let failure { throw failure }
        return document
    }
}

private struct ReadFailed: Error {}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ date: Date) { current = date }
    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

@Suite(.serialized) struct HealthSyncerTests {
    private func syncer(_ reader: any HealthReading, _ dir: TempDir, _ clock: Clock) -> (HealthSyncer, CaptureQueue) {
        let queue = makeQueue(dir)
        return (HealthSyncer(reader: reader, queue: queue, stateFile: dir.url.deletingLastPathComponent().appendingPathComponent("health-sync.json"),
                             calendar: calendar(), now: { clock.now }), queue)
    }

    @Test func whatItReadsIsOneDurableCaptureMarkedHealth() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let clock = Clock(morning)
        let reader = FakeReader(sample())
        let (syncer, queue) = syncer(reader, dir, clock)
        try await syncer.connect()
        #expect(reader.requests == 1)
        #expect(await syncer.state.phase == .askedNothingSent, "asking is not a connection: iOS never says whether it was allowed")

        #expect(try await syncer.syncNow() == sample().sampleCount)
        let item = try #require(try await queue.pending().first)
        #expect(try await queue.pending().count == 1)
        #expect(item.kind == .file)
        #expect(item.fileName == "apple-health.json")
        #expect(item.context == "health")
        #expect(item.capturedAt == "2026-12-22T14:20:00.000Z")
        let payload = try Data(contentsOf: try #require(queue.payloadURL(item)))
        #expect(try JSONDecoder().decode(AppleHealthDocument.self, from: payload) == sample())
        #expect(await syncer.state.phase == .sent(samples: sample().sampleCount, at: morning))
        #expect(HealthSyncState.load(from: dir.url.deletingLastPathComponent().appendingPathComponent("health-sync.json")).lastSampleCount == sample().sampleCount)
    }

    @Test func theCaptureTravelsAsAnOrdinaryFileUploadWithTheHealthContext() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let (syncer, queue) = syncer(FakeReader(sample()), dir, Clock(morning))
        try await syncer.connect()
        try await syncer.syncNow()
        let uploads = FakeUploads()
        #expect(await deliverAll(queue, uploads).delivered == 1)
        let form = try #require(uploads.forms().first)
        #expect(form.field("context") == "health")
        #expect(form.field("client") == "ios/1.0 (12)")
        let file = try #require(form.file("file"))
        #expect((file.fileName, file.contentType) == ("apple-health.json", "application/json"))
        #expect(try JSONDecoder().decode(AppleHealthDocument.self, from: file.data).schema == "humanware.apple-health/1")
        #expect(form.field("note") == nil && form.field("audio") == nil)
    }

    @Test func comingForwardReadsOnlyWhenMoreThanHalfAnHourHasPassed() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let clock = Clock(morning)
        let reader = FakeReader(sample())
        let (syncer, queue) = syncer(reader, dir, clock)
        #expect(try await syncer.syncIfDue() == nil, "not asked yet: it does not read")
        try await syncer.connect()
        #expect(try await syncer.syncIfDue() == sample().sampleCount)
        clock.advance(10 * 60)
        #expect(try await syncer.syncIfDue() == nil)
        clock.advance(21 * 60)
        #expect(try await syncer.syncIfDue() == sample().sampleCount)
        #expect(reader.readCount == 2)
        #expect(try await queue.pending().count == 2)
    }

    @Test func syncNowReadsAtOnceWhateverTheClockSays() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let clock = Clock(morning)
        let (syncer, queue) = syncer(FakeReader(sample()), dir, clock)
        try await syncer.connect()
        try await syncer.syncNow()
        clock.advance(60)
        try await syncer.syncNow()
        #expect(try await queue.pending().count == 2)
    }

    @Test func nothingInAppleHealthQueuesNothingAndIsNotReadAgainForHalfAnHour() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let clock = Clock(morning)
        let reader = FakeReader(HealthWindow(now: morning, calendar: calendar()).document())
        let (syncer, queue) = syncer(reader, dir, clock)
        try await syncer.connect()
        #expect(try await syncer.syncNow() == 0)
        #expect(try await queue.pending().isEmpty)
        #expect(await syncer.state.phase == .askedNothingSent)
        clock.advance(60)
        #expect(try await syncer.syncIfDue() == nil)
        #expect(reader.readCount == 1)
    }

    @Test func aFailedReadIsRecordedAndRaisedAndQueuesNothing() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let reader = FakeReader(sample())
        reader.failure = ReadFailed()
        let (syncer, queue) = syncer(reader, dir, Clock(morning))
        try await syncer.connect()
        await #expect(throws: ReadFailed.self) { try await syncer.syncNow() }
        #expect(try await queue.pending().isEmpty)
        #expect(await syncer.state.lastError != nil)
        #expect(await syncer.state.lastSentAt == nil)
    }

    @Test func itNeverReadsWithoutHavingAskedAndSaysSoWhereAppleHealthDoesNotExist() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let reader = FakeReader(sample())
        let (syncer, queue) = syncer(reader, dir, Clock(morning))
        await #expect(throws: HealthSyncError.notAsked) { try await syncer.syncNow() }
        #expect(reader.readCount == 0)
        #expect(try await queue.pending().isEmpty)

        let (none, _) = self.syncer(UnavailableHealthReader(), dir, Clock(morning))
        #expect(!none.isAvailable)
        await #expect(throws: HealthSyncError.unavailable) { try await none.connect() }
        #expect(await none.state.phase == .notAsked)
    }
}


@Suite(.serialized) struct HealthSyncerAccessTests {
    private func syncer(_ reader: any HealthReading, _ dir: TempDir, _ clock: Clock) -> (HealthSyncer, CaptureQueue) {
        let queue = makeQueue(dir)
        return (HealthSyncer(reader: reader, queue: queue, stateFile: dir.url.deletingLastPathComponent().appendingPathComponent("health-sync.json"),
                             calendar: calendar(), now: { clock.now }), queue)
    }

    @Test func anUpdateThatReadsMoreAsksOnceOnComingForwardAndReadsAtOnce() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let clock = Clock(morning)
        let reader = FakeReader(sample())
        let (syncer, queue) = syncer(reader, dir, clock)
        try await syncer.connect()
        try await syncer.syncNow()
        #expect(reader.requests == 1)
        clock.advance(60)
        reader.needsAccess = true
        #expect(try await syncer.syncIfDue() == sample().sampleCount, "not half an hour on, but the sheet is due, so it asks and reads")
        #expect(reader.requests == 2)
        clock.advance(60)
        #expect(try await syncer.syncIfDue() == nil, "once asked, HealthKit no longer says it is due")
        #expect(reader.requests == 2)
        #expect(try await queue.pending().count == 2)
    }

    @Test func itNeverAsksBeforeTheOwnerConnectedEvenWhenHealthKitSaysItIsDue() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let reader = FakeReader(sample())
        reader.needsAccess = true
        let (syncer, _) = syncer(reader, dir, Clock(morning))
        #expect(try await syncer.syncIfDue() == nil)
        #expect(reader.requests == 0 && reader.readCount == 0)
    }

    @Test func whatWasReadIsCountedByKindAndByWeighInEvenWhenItIsNothing() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let reader = FakeReader(HealthWindow(now: morning, calendar: calendar()).document(days: [.init(day: "2026-12-21", steps: 10)]))
        let (syncer, _) = syncer(reader, dir, Clock(morning))
        try await syncer.connect()
        try await syncer.syncNow()
        #expect(await syncer.state.lastMetricCount == 1)
        #expect(await syncer.state.lastWeightCount == 0, "zero weigh-ins is said, not left blank")
        reader.document = sample()
        try await syncer.syncNow()
        #expect(await syncer.state.lastMetricCount == 14)
        #expect(await syncer.state.lastWeightCount == 1)
    }

    @Test func aDocumentLargerThanIntakeTakesIsRefusedInWordsAndQueuesNothing() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let rows = (0..<60_000).map { AppleHealthDocument.MetricDay(type: "StepCount", day: "2026-12-\(10 + $0 % 10)", unit: "count", sum: Double($0)) }
        let reader = FakeReader(HealthWindow(now: morning, calendar: calendar()).document(metrics: rows))
        let (syncer, queue) = syncer(reader, dir, Clock(morning))
        try await syncer.connect()
        await #expect(throws: HealthSyncError.self) { try await syncer.syncNow() }
        #expect(try await queue.pending().isEmpty)
        #expect(await syncer.state.lastError?.contains("tooLarge") == true)
    }
}

@Suite struct HealthTypesTests {
    private var everyQuantity: [String] {
        HealthTypes.dailyQuantities.map(\.name) + HealthTypes.sparseQuantities.map(\.name) + HealthTypes.dedicatedQuantities
    }

    @Test func eachTypeIsReadInOnePlaceOnly() {
        #expect(Set(everyQuantity).count == everyQuantity.count)
        #expect(Set(HealthTypes.categories).count == HealthTypes.categories.count)
        #expect(Set(everyQuantity).isDisjoint(with: HealthTypes.categories))
        #expect(everyQuantity.count == 121, "the iOS 27.2 SDK defines 121 quantity types; check-health-types.py compares the whole list with the SDK")
        #expect(HealthTypes.categories.count == 70)
    }

    @Test func theWeighInsAndTheDevicesThatWriteThemAreSparseAndEverythingASensorWritesIsDaily() {
        let sparse = Set(HealthTypes.sparseQuantities.map(\.name))
        #expect(sparse == ["BodyMassIndex", "LeanBodyMass", "Height", "WaistCircumference", "BloodGlucose", "BodyTemperature",
                           "BasalBodyTemperature", "BloodAlcoholContent", "ForcedExpiratoryVolume1", "ForcedVitalCapacity", "PeakExpiratoryFlowRate"])
        #expect(HealthTypes.dedicatedQuantities.contains("BodyMass"))
        let daily = Set(HealthTypes.dailyQuantities.map(\.name))
        #expect(["StepCount", "HeartRate", "RestingHeartRate", "HeartRateVariabilitySDNN", "OxygenSaturation", "VO2Max", "TimeInDaylight"].allSatisfy(daily.contains))
        #expect(!daily.contains("BodyMass") && !daily.contains("BloodGlucose"))
    }

    @Test func percentTypesAreTheOnesHealthKitHoldsAsAFraction() {
        let percent = HealthTypes.dailyQuantities.filter { $0.unit == "%" }.map(\.name).sorted()
        #expect(percent == ["AppleWalkingSteadiness", "AtrialFibrillationBurden", "OxygenSaturation", "PeripheralPerfusionIndex",
                            "WalkingAsymmetryPercentage", "WalkingDoubleSupportPercentage"])
    }

    #if canImport(HealthKit)
    /// HealthKit exists on macOS too, so the units the list names can be parsed here; HKUnit(from:) raises on a string it does not know.
    /// A type this macOS does not know (one newer than it) is skipped, as the phone skips it.
    @Test func everyUnitParsesAndFitsItsTypeWhereThisMacKnowsTheType() throws {
        var checked = 0
        for quantity in HealthTypes.dailyQuantities + HealthTypes.sparseQuantities {
            guard let type = HKObjectType.quantityType(forIdentifier: HKQuantityTypeIdentifier(rawValue: "HKQuantityTypeIdentifier" + quantity.name)) else { continue }
            #expect(type.is(compatibleWith: HKUnit(from: quantity.unit)), "\(quantity.name) is not measured in \(quantity.unit)")
            checked += 1
        }
        #expect(checked > 100, "this Mac should know nearly all of them; \(checked) checked")
        for name in HealthTypes.categories {
            _ = HKObjectType.categoryType(forIdentifier: HKCategoryTypeIdentifier(rawValue: "HKCategoryTypeIdentifier" + name))
        }
    }
    #endif
}


@Suite(.serialized) struct HealthHistoryTests {
    private let longAgo = Date(timeIntervalSince1970: 1_797_949_200 - 155 * 86_400) // 155 days before `morning`

    private func syncer(_ reader: any HealthReading, _ dir: TempDir, _ clock: Clock) -> (HealthSyncer, CaptureQueue) {
        let queue = makeQueue(dir)
        return (HealthSyncer(reader: reader, queue: queue, stateFile: dir.url.deletingLastPathComponent().appendingPathComponent("health-sync.json"),
                             calendar: calendar(), now: { clock.now }), queue)
    }

    private func documents(_ queue: CaptureQueue) async throws -> [AppleHealthDocument] {
        try await queue.pending().map { try JSONDecoder().decode(AppleHealthDocument.self, from: Data(contentsOf: try #require(queue.payloadURL($0)))) }
            .sorted { $0.fromDay < $1.fromDay }
    }

    @Test func everyDayFromTheFirstSampleToYesterdayIsQueuedOnceInWindowsOfSixtyDaysAndNeverToday() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let reader = FakeReader(sample())
        reader.earliest = longAgo
        let (syncer, queue) = syncer(reader, dir, Clock(morning))
        try await syncer.connect()
        #expect(try await syncer.syncHistory() == 3)
        let sent = try await documents(queue)
        let days = sent.flatMap { $0.days.map(\.day) }
        #expect(sent.map { $0.days.count } == [60, 60, 35])
        #expect(days.first == "2026-07-20" && days.last == "2026-12-21", "the 22nd is today: the ordinary read has it")
        #expect(Set(days).count == days.count, "no day twice")
        #expect(sent.allSatisfy { $0.schema == "humanware.apple-health/1" && $0.weights.isEmpty && $0.sleep.isEmpty && $0.samples.isEmpty })
        #expect(sent.map { [$0.fromDay, $0.toDay] } == [["2026-07-20", "2026-09-17"], ["2026-09-18", "2026-11-16"], ["2026-11-17", "2026-12-21"]])
        let state = await syncer.state
        #expect(state.historyDoneAt == morning && state.historyThrough != nil)
    }

    @Test func aRunThatWasCutOffContinuesAfterTheLastDayQueuedAndNothingIsSentTwice() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let reader = FakeReader(sample())
        reader.earliest = longAgo
        reader.historyFailsOnCall = 2
        let (syncer, queue) = syncer(reader, dir, Clock(morning))
        try await syncer.connect()
        await #expect(throws: ReadFailed.self) { try await syncer.syncHistory() }
        #expect(try await queue.pending().count == 1)
        #expect(await syncer.state.historyDoneAt == nil)
        #expect(try await syncer.syncHistory() == 2, "the rest, from the day after the one that was queued")
        let days = try await documents(queue).flatMap { $0.days.map(\.day) }
        #expect(days.count == 155 && Set(days).count == 155)
        #expect(reader.historyWindows.map(\.fromDay) == ["2026-07-20", "2026-09-18", "2026-09-18", "2026-11-17"], "the failed window is read again, none before it")
    }

    @Test func aFinishedHistoryIsNotSentAgainUnlessAskedToStartOver() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let reader = FakeReader(sample())
        reader.earliest = longAgo
        let (syncer, queue) = syncer(reader, dir, Clock(morning))
        try await syncer.connect()
        #expect(try await syncer.syncHistory() == 3)
        #expect(try await syncer.syncHistory() == 0, "tapped twice: nothing more")
        #expect(try await queue.pending().count == 3)
        #expect(try await syncer.syncHistory(restart: true) == 3, "the owner asked again; the importer changes nothing for a day it has")
        #expect(try await queue.pending().count == 6)
    }

    @Test func aPhoneWithNothingInAppleHealthIsDoneAtOnceAndQueuesNothing() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let (syncer, queue) = syncer(FakeReader(sample()), dir, Clock(morning))
        try await syncer.connect()
        #expect(try await syncer.syncHistory() == 0)
        #expect(try await queue.pending().isEmpty)
        #expect(await syncer.state.historyDoneAt == morning)
    }

    @Test func itNeverStartsBeforeThePermissionWasAsked() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let (syncer, _) = syncer(FakeReader(sample()), dir, Clock(morning))
        await #expect(throws: HealthSyncError.notAsked) { try await syncer.syncHistory() }
    }

    @Test func aDocumentLargerThanTheLimitIsCutAtADayAndEveryDayIsInExactlyOnePart() throws {
        let window = HealthWindow(now: morning, calendar: calendar(), days: 14)
        var days: [AppleHealthDocument.Day] = [], metrics: [AppleHealthDocument.MetricDay] = []
        for offset in 0..<14 {
            let day = window.day(calendar().date(byAdding: .day, value: offset, to: window.start)!)
            days.append(.init(day: day, steps: 1000))
            for type in ["HeartRate", "StepCount", "OxygenSaturation"] { metrics.append(.init(type: type, day: day, unit: "count", sum: 1)) }
        }
        var sessions = days.map { AppleHealthDocument.Workout(id: $0.day, at: $0.day + "T15:00:00Z",
            activity: "swimming", durationSeconds: 90, meters: 100, via: "watch") }
        sessions[0].heartRates = [[0, 98.5], [45.1, 123], [45.1, 124], [89, 132]]
        sessions[0].track = [[45, 50, 130], [90, 100]]
        let whole = window.document(days: days, workouts: sessions, metrics: metrics)
        #expect(try whole.split(maxBytes: 1_000_000) == [whole])
        let limit = try whole.encoded().count / 3
        let uploads = try whole.captureFiles(limit: whole.encoded().count - 1)
        #expect(uploads.count == 2)
        let decoded = try uploads.map { try JSONDecoder().decode(AppleHealthDocument.self, from: $0) }
        #expect(decoded.flatMap { $0.workouts } == sessions)
        #expect(decoded.flatMap { $0.metrics } == metrics)
        let parts = try whole.split(maxBytes: limit)
        #expect(parts.flatMap(\.workouts) == sessions)
        #expect(parts.allSatisfy { part in part.workouts.allSatisfy { $0.id >= part.fromDay && $0.id <= part.toDay } })
        #expect(parts.count >= 3)
        #expect(try parts.allSatisfy { try $0.encoded().count <= limit })
        #expect(parts.flatMap { $0.days.map(\.day) } == days.map(\.day), "in order, none twice, none lost")
        #expect(parts.flatMap(\.metrics).count == metrics.count)
        #expect(parts.allSatisfy { Set($0.metrics.map(\.day)).isSubset(of: Set($0.days.map(\.day))) && $0.fromDay == $0.days.first?.day && $0.toDay == $0.days.last?.day })
        #expect(try window.document(days: [days[0]]).split(maxBytes: 10).count == 1, "one day cannot be cut further")
    }
}
