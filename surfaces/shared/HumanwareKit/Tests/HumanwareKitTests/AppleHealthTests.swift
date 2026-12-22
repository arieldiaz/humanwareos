import Foundation
import Testing
@testable import HumanwareKit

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
        workouts: [.init(id: "K-1", at: "2026-12-21T22:00:00Z", activity: "running", durationSeconds: 1800, activeKcal: 310, via: "Apple Watch")])
}

@Suite struct AppleHealthDocumentTests {
    @Test func theDocumentIsTheShapeTheImporterReads() throws {
        let object = try #require(try JSONSerialization.jsonObject(with: sample().encoded()) as? [String: Any])
        #expect(Set(object.keys) == ["schema", "generatedAt", "timeZone", "fromDay", "toDay", "days", "weights", "bodyFat", "bloodPressure", "sleep", "workouts"])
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
        #expect(sample().sampleCount == 2 + 1 + 1 + 1 + 2 + 1)
        #expect(HealthWindow(now: morning, calendar: calendar()).document().sampleCount == 0)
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

    init(_ document: AppleHealthDocument) { self.document = document }
    var isAvailable: Bool { true }
    var requests: Int { lock.withLock { asked } }
    var readCount: Int { lock.withLock { reads } }
    func requestAccess() async throws { lock.withLock { asked += 1 } }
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

        #expect(try await syncer.syncNow() == 8)
        let item = try #require(try await queue.pending().first)
        #expect(try await queue.pending().count == 1)
        #expect(item.kind == .file)
        #expect(item.fileName == "apple-health.json")
        #expect(item.context == "health")
        #expect(item.capturedAt == "2026-12-22T14:20:00.000Z")
        let payload = try Data(contentsOf: try #require(queue.payloadURL(item)))
        #expect(try JSONDecoder().decode(AppleHealthDocument.self, from: payload) == sample())
        #expect(await syncer.state.phase == .sent(samples: 8, at: morning))
        #expect(HealthSyncState.load(from: dir.url.deletingLastPathComponent().appendingPathComponent("health-sync.json")).lastSampleCount == 8)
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
        #expect(try await syncer.syncIfDue() == 8)
        clock.advance(10 * 60)
        #expect(try await syncer.syncIfDue() == nil)
        clock.advance(21 * 60)
        #expect(try await syncer.syncIfDue() == 8)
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
