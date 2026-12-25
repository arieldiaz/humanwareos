import AVFoundation
import Foundation
import Testing
@testable import HumanwareKit

/// A clock the tests move.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ date: Date = baseDate) { current = date }
    var date: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

/// A store in a temporary folder, with the clock, room and movie length faked.
struct VideoFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("HumanwareVideoTests-\(UUID().uuidString)", isDirectory: true)
    let clock = TestClock()
    let free: FreeBox
    let store: VideoSessionStore

    final class FreeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int64
        init(_ value: Int64) { self.value = value }
        var bytes: Int64 { get { lock.withLock { value } } set { lock.withLock { value = newValue } } }
    }

    init(free: Int64 = 50_000_000_000, movieLength: TimeInterval? = 12.34) {
        let clock = clock
        let box = FreeBox(free)
        self.free = box
        store = VideoSessionStore(directory: root.appendingPathComponent("sessions", isDirectory: true), now: { clock.date },
                                  freeSpace: { box.bytes }, movieDuration: { _ in movieLength })
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    static let settings = VideoSettings(width: 1920, height: 1080, fps: 60, codec: "hevc", videoBitRate: 6_000_000, audio: true, lens: "wide")

    /// A session with one take per entry of `sizes`, stopped.
    @discardableResult
    func session(sizes: [Int] = [1000], finish: Bool = true) async throws -> VideoSessionRecord {
        let record = try store.begin(settings: Self.settings, client: "ios/0.2.25 (1)", location: nil)
        for (offset, size) in sizes.enumerated() {
            let (index, url) = try store.openTake(record.id)
            try Data(repeating: UInt8(offset + 1), count: size).write(to: url)
            try await store.closeTake(record.id, index: index, startedAt: clock.date, endedBy: offset == sizes.count - 1 ? .stop : .interrupted)
            clock.advance(60)
        }
        guard finish else { return store.record(record.id) ?? record }
        _ = try store.finish(record.id)
        return try #require(store.record(record.id))
    }
}

@Suite struct VideoRulesTests {
    @Test func hoursOfRoomFollowFreeBytesAndTheChosenRate() {
        // 6 Mbps video and 64 kbps sound is 2.7288 GB an hour; the last gigabyte is never counted.
        #expect(VideoRules.bytesPerHour(fps: 60) == 2_728_800_000)
        #expect(VideoRules.bytesPerHour(fps: 30) == 1_828_800_000)
        #expect(VideoRules.roomText(freeBytes: 214_000_000_000, fps: 60) == "Room for 78 h")
        #expect(VideoRules.roomText(freeBytes: 214_000_000_000, fps: 30) == "Room for 116 h")
        #expect(VideoRules.roomText(freeBytes: 2_000_000_000, fps: 60) == "Room for 21 min")
        #expect(VideoRules.roomText(freeBytes: 1_000_000_000, fps: 60) == "No room")
        #expect(VideoRules.roomText(freeBytes: 0, fps: 30) == "No room")
        #expect(VideoRules.hoursOfRoom(freeBytes: 1_000_000_000 + 2_728_800_000, fps: 60) == 1)
    }

    @Test func theRateAskedFollowsTheMotion() {
        #expect(VideoRules.videoBitRate(fps: 60) == 6_000_000)
        #expect(VideoRules.videoBitRate(fps: 30) == 4_000_000)
        #expect(VideoRules.defaultFps == 60 && VideoRules.reducedFps == 30)
    }

    @Test func sizesLengthsAndClocksReadPlainly() {
        #expect(VideoRules.sizeText(2_800_000_000) == "2.8 GB")
        #expect(VideoRules.sizeText(1_949_000_000) == "1.9 GB")
        #expect(VideoRules.sizeText(310_400_000) == "310 MB")
        #expect(VideoRules.sizeText(12_000) == "12 KB")
        #expect(VideoRules.sizeText(0) == "0 KB")
        #expect(VideoRules.durationText(3749.2) == "1 h 2 min")
        #expect(VideoRules.durationText(2880) == "48 min")
        #expect(VideoRules.durationText(7200) == "2 h")
        #expect(VideoRules.durationText(41) == "41 s")
        #expect(VideoRules.durationText(59.9) == "59 s")
        #expect(VideoRules.durationText(.nan) == "0 s")
        #expect(VideoRules.clockText(2470) == "00:41:10")
        #expect(VideoRules.clockText(-5) == "00:00:00")
        #expect(VideoRules.takesText(1) == "one take" && VideoRules.takesText(2) == "two takes" && VideoRules.takesText(5) == "5 takes")
    }

    @Test func theVideoAddressReplacesTheLastComponentOfTheCaptureAddress() throws {
        let capture = try #require(URL(string: "https://os.arieldiaz.com/voice-intake/device/capture"))
        #expect(VideoRules.videoBase(captureURL: capture)?.absoluteString == "https://os.arieldiaz.com/voice-intake/device/video")
        let trailing = try #require(URL(string: "https://os.example.test:8443/device/capture/?x=1"))
        #expect(VideoRules.videoBase(captureURL: trailing)?.absoluteString == "https://os.example.test:8443/device/video")
        #expect(VideoRules.videoBase(captureURL: try #require(URL(string: "https://os.example.test/"))) == nil)
    }

    @Test func labelsAndIdentifiersFollowTheContract() {
        #expect(VideoRules.isValidLabel("tennis") && VideoRules.isValidLabel("a-1") && !VideoRules.isValidLabel("Tennis")
                && !VideoRules.isValidLabel("") && !VideoRules.isValidLabel(String(repeating: "a", count: 33)))
        let id = VideoRules.newSessionId()
        #expect(VideoRules.isValidSessionId(id) && id.count == 32 && id != VideoRules.newSessionId())
        #expect(!VideoRules.isValidSessionId("ABC") && !VideoRules.isValidSessionId(id.uppercased()))
    }

    @Test func datesReadAsToday() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        let locale = Locale(identifier: "en_US")
        let now = try #require(VideoRules.date("2026-12-22T21:30:00.000Z")) // 16:30 in New York
        // Current ICU puts a narrow no-break space before AM and PM.
        func text(_ iso: String) throws -> String {
            VideoRules.whenText(try #require(VideoRules.date(iso)), now: now, calendar: calendar, locale: locale).replacingOccurrences(of: "\u{202F}", with: " ")
        }
        #expect(try text("2026-12-22T21:02:11.000Z") == "Today, 4:02 PM")
        #expect(try text("2026-12-21T15:00:00.000Z") == "Yesterday")
        #expect(try text("2026-12-20T15:00:00.000Z") == "Sun, Dec 20")
    }
}

@Suite struct VideoManifestTests {
    private func record() -> VideoSessionRecord {
        var record = VideoSessionRecord(sessionId: "0123456789abcdef0123456789abcdef", startedAt: "2026-12-22T21:02:11.000Z",
                                        client: "ios/0.2.25 (202612230130)", location: CaptureLocation(latitude: 42.36, longitude: -71.06, city: "Boston", state: "MA", name: "Court 3"),
                                        settings: VideoFixture.settings)
        record.label = "tennis"
        record.note = "Serve practice"
        record.endedAt = "2026-12-22T22:04:40.000Z"
        record.phase = .saved
        record.takes = [VideoTake(index: 1, bytes: 123, sha256: String(repeating: "a", count: 64), startedAt: "2026-12-22T21:02:11.000Z",
                                  durationSeconds: 3749.2, endedBy: .stop)]
        record.events = [VideoEvent(at: "2026-12-22T21:40:00.000Z", kind: "thermal", detail: "serious")]
        return record
    }

    @Test func theManifestIsExactlyTheContractsJSON() throws {
        let data = try #require(record().manifest).encoded()
        let expected = #"{"client":"ios\/0.2.25 (202612230130)","endedAt":"2026-12-22T22:04:40.000Z","events":[{"at":"2026-12-22T21:40:00.000Z","detail":"serious","kind":"thermal"}],"label":"tennis","location":{"city":"Boston","latitude":42.36,"longitude":-71.06,"name":"Court 3","state":"MA"},"note":"Serve practice","schema":"humanware.video-session\/1","sessionId":"0123456789abcdef0123456789abcdef","settings":{"audio":true,"codec":"hevc","fps":60,"height":1080,"lens":"wide","videoBitRate":6000000,"width":1920},"startedAt":"2026-12-22T21:02:11.000Z","takes":[{"bytes":123,"durationSeconds":3749.2,"endedBy":"stop","index":1,"sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","startedAt":"2026-12-22T21:02:11.000Z"}]}"#
        // `withoutEscapingSlashes` keeps the slashes plain.
        #expect(String(decoding: data, as: UTF8.self) == expected.replacingOccurrences(of: "\\/", with: "/"))
    }

    @Test func aSessionWithNoLabelNoteOrEventsLeavesThoseKeysOut() throws {
        var bare = record()
        bare.label = nil
        bare.note = "  \n "
        bare.events = []
        bare.location = nil
        bare.settings.videoBitRate = nil
        let data = try #require(bare.manifest).encoded()
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["schema", "sessionId", "startedAt", "endedAt", "client", "settings", "takes"])
        let settings = try #require(object["settings"] as? [String: Any])
        #expect(settings["videoBitRate"] == nil && settings["fps"] as? Int == 60)
    }

    @Test func aLongNoteIsCutAtTheLimitAndStillRecordingHasNoManifest() throws {
        var long = record()
        long.note = String(repeating: "x", count: 25_000)
        #expect(try #require(long.manifest).note?.count == VideoRules.noteLimit)
        var recording = record()
        recording.endedAt = nil
        recording.phase = .recording
        #expect(recording.manifest == nil)
    }

    @Test func takesAreListedInOrderAndEveryEndedByRoundTrips() throws {
        var many = record()
        many.takes = [2, 1].map { VideoTake(index: $0, bytes: 1, sha256: "b", startedAt: "s", durationSeconds: 1, endedBy: .recovered) }
        #expect(try #require(many.manifest).takes.map(\.index) == [1, 2])
        for reason in ["stop", "interrupted", "background", "thermal", "storage", "error", "recovered"] {
            #expect(VideoEndedBy(rawValue: reason)?.rawValue == reason)
        }
    }
}

@Suite struct VideoSessionStoreTests {
    @Test func theRecordIsOnDiskBeforeRecordingStarts() throws {
        let fixture = VideoFixture(); defer { fixture.cleanup() }
        let record = try fixture.store.begin(settings: VideoFixture.settings, client: "ios/1", location: nil)
        let file = fixture.store.sessionDirectory(record.id).appendingPathComponent("session.json")
        #expect(FileManager.default.fileExists(atPath: file.path))
        let stored = try #require(fixture.store.record(record.id))
        #expect(stored.phase == .recording && stored.takes.isEmpty && stored.endedAt == nil && stored.label == nil)
        #expect(VideoRules.isValidSessionId(record.id))
        #expect(stored.startedAt == "2026-10-26T16:03:12.345Z")
        #expect(stored.state(paired: true, paused: false, progress: nil) == .recording)
        #expect(stored.manifest == nil)
    }

    @Test func aSessionDoesNotStartWithoutRoomForIt() throws {
        let fixture = VideoFixture(free: 1_999_999_999); defer { fixture.cleanup() }
        #expect(throws: VideoSessionError.lowStorage) {
            try fixture.store.begin(settings: VideoFixture.settings, client: "ios/1", location: nil)
        }
        #expect(fixture.store.sessions().isEmpty)
    }

    @Test func takesGetNumbersFileNamesAndMeasuredFacts() async throws {
        let fixture = VideoFixture(); defer { fixture.cleanup() }
        let record = try await fixture.session(sizes: [4096, 2048], finish: false)
        #expect(record.takes.map(\.index) == [1, 2] && record.takes.map(\.bytes) == [4096, 2048])
        #expect(record.takes.map(\.endedBy) == [.interrupted, .stop])
        #expect(record.takes[0].durationSeconds == 12.3 && record.takes[0].startedAt == "2026-10-26T16:03:12.345Z")
        let file = fixture.store.takeURL(record.id, 1)
        #expect(file.lastPathComponent == "take-1.mov")
        let digest = try DeviceSignature.digest(of: file)
        #expect(record.takes[0].sha256 == digest)
        #expect(record.totalBytes == 6144 && record.state(paired: true, paused: false, progress: nil) == .recording)
        let next = try fixture.store.openTake(record.id)
        #expect(next.index == 3 && next.url.lastPathComponent == "take-3.mov")
    }

    @Test func aTakeWhoseMovieCannotBeReadTakesItsLengthFromTheClock() async throws {
        let fixture = VideoFixture(movieLength: nil); defer { fixture.cleanup() }
        let record = try fixture.store.begin(settings: VideoFixture.settings, client: "ios/1", location: nil)
        let (index, url) = try fixture.store.openTake(record.id)
        try Data(count: 10).write(to: url)
        let started = fixture.clock.date
        fixture.clock.advance(61.27)
        let take = try #require(try await fixture.store.closeTake(record.id, index: index, startedAt: started, endedBy: .error))
        #expect(take.durationSeconds == 61.3 && take.endedBy == .error)
    }

    @Test func theSessionsFolderIsOutOfBackupsAtStartAndAgainAtLaunch() throws {
        let fixture = VideoFixture(); defer { fixture.cleanup() }
        func excluded(_ url: URL) throws -> Bool? { try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup }
        let record = try fixture.store.begin(settings: VideoFixture.settings, client: "ios/1", location: nil)
        #expect(try excluded(fixture.store.directory) == true)
        #expect(try excluded(fixture.store.sessionDirectory(record.id)) == true)

        // The mark lost (a folder recreated by a restore): the next launch sets it again.
        var url = fixture.store.directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = false
        try url.setResourceValues(values)
        #expect(try excluded(url) == false)
        let relaunched = VideoSessionStore(directory: fixture.store.directory, freeSpace: { 50_000_000_000 })
        try relaunched.prepareRoot()
        #expect(try excluded(url) == true)
    }

    @Test func recoveryAtLaunchAlsoRestoresTheBackupMark() async throws {
        let fixture = VideoFixture(); defer { fixture.cleanup() }
        _ = try fixture.store.begin(settings: VideoFixture.settings, client: "ios/1", location: nil)
        var url = fixture.store.directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = false
        try url.setResourceValues(values)
        let relaunched = VideoSessionStore(directory: fixture.store.directory, freeSpace: { 50_000_000_000 })
        await relaunched.recoverInterrupted()
        #expect(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }

    @Test func noManifestEverListsAnEmptyTakeOrOneWithoutANumericLength() async throws {
        let fixture = VideoFixture(movieLength: nil); defer { fixture.cleanup() }
        // A recovered take whose movie cannot be read still carries a number, from the clock.
        let record = try fixture.store.begin(settings: VideoFixture.settings, client: "ios/1", location: nil)
        try Data(count: 64).write(to: try fixture.store.openTake(record.id).url)
        try Data().write(to: fixture.store.takeURL(record.id, 2))
        let relaunched = VideoSessionStore(directory: fixture.store.directory, now: { fixture.clock.date },
                                           freeSpace: { 50_000_000_000 }, movieDuration: { _ in nil })
        let session = try #require(await relaunched.recoverInterrupted().first)
        let data = try #require(session.manifest).encoded()
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let takes = try #require(object["takes"] as? [[String: Any]])
        #expect(takes.count == 1)
        for take in takes {
            #expect((take["bytes"] as? Int ?? 0) >= 1)
            #expect(take["durationSeconds"] is NSNumber)
        }
    }

    @Test func aTakeWithNoBytesIsDroppedAndAnEmptySessionIsRemoved() async throws {
        let fixture = VideoFixture(); defer { fixture.cleanup() }
        let record = try fixture.store.begin(settings: VideoFixture.settings, client: "ios/1", location: nil)
        let (index, url) = try fixture.store.openTake(record.id)
        try Data().write(to: url)
        #expect(try await fixture.store.closeTake(record.id, index: index, startedAt: fixture.clock.date, endedBy: .stop) == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(try fixture.store.finish(record.id) == nil)
        #expect(fixture.store.sessions().isEmpty)
    }

    @Test func stoppingEndsTheSessionAndOpensItsLabelAndNoteToTheOwner() async throws {
        let fixture = VideoFixture(); defer { fixture.cleanup() }
        let record = try await fixture.session(sizes: [100])
        #expect(record.phase == .saved && record.endedAt == "2026-10-26T16:04:12.345Z" && record.manifest != nil)
        #expect(record.state(paired: true, paused: false, progress: nil) == .saved)
        try fixture.store.setLabel(record.id, "swim")
        try fixture.store.setNote(record.id, "Second lap felt slow")
        #expect(fixture.store.record(record.id)?.label == "swim" && fixture.store.record(record.id)?.note == "Second lap felt slow")
        try fixture.store.setLabel(record.id, nil)
        try fixture.store.setNote(record.id, "  ")
        #expect(fixture.store.record(record.id)?.label == nil && fixture.store.record(record.id)?.note == nil)
        #expect(throws: VideoSessionError.invalidLabel) { try fixture.store.setLabel(record.id, "Not Valid") }
    }

    @Test func labelAndNoteAreClosedOnceTheSessionIsDelivered() async throws {
        let fixture = VideoFixture(); defer { fixture.cleanup() }
        let record = try await fixture.session(sizes: [100])
        fixture.store.change(record.id) { $0.delivery.deliveredAt = fixture.clock.date }
        #expect(throws: VideoSessionError.closed) { try fixture.store.setNote(record.id, "late") }
        #expect(throws: VideoSessionError.closed) { try fixture.store.setLabel(record.id, "tennis") }
        let recording = try await fixture.session(sizes: [100], finish: false)
        #expect(throws: VideoSessionError.closed) { try fixture.store.setNote(recording.id, "too early") }
    }

    @Test func aSessionBeingRecordedCannotBeDeletedButAnUnsentOneCan() async throws {
        let fixture = VideoFixture(); defer { fixture.cleanup() }
        let live = try await fixture.session(sizes: [100], finish: false)
        #expect(throws: VideoSessionError.closed) { try fixture.store.discard(live.id) }
        let done = try await fixture.session(sizes: [100])
        let file = fixture.store.takeURL(done.id, 1)
        try fixture.store.discard(done.id)
        #expect(!FileManager.default.fileExists(atPath: file.path) && fixture.store.record(done.id) == nil)
        #expect(throws: VideoSessionError.notFound) { try fixture.store.discard(done.id) }
    }

    @Test func aSessionCutOffMidTakeIsRecoveredWithWhatItsFilesHold() async throws {
        let fixture = VideoFixture(); defer { fixture.cleanup() }
        // Take 1 was closed; take 2 was being written when the app died; take 3 never got a byte.
        let record = try await fixture.session(sizes: [500], finish: false)
        let two = try fixture.store.openTake(record.id)
        try Data(repeating: 9, count: 700).write(to: two.url)
        try FileManager.default.setAttributes([.creationDate: fixture.clock.date.addingTimeInterval(-30),
                                               .modificationDate: fixture.clock.date], ofItemAtPath: two.url.path)
        try Data().write(to: fixture.store.takeURL(record.id, 3))

        // A new process: nothing is live.
        let relaunched = VideoSessionStore(directory: fixture.store.directory, now: { fixture.clock.date },
                                           freeSpace: { 50_000_000_000 }, movieDuration: { _ in nil })
        let recovered = await relaunched.recoverInterrupted()
        let session = try #require(recovered.first)
        #expect(recovered.count == 1 && session.id == record.id && session.phase == .saved)
        #expect(session.takes.map(\.index) == [1, 2] && session.takes.map(\.endedBy) == [.stop, .recovered])
        let digest = try DeviceSignature.digest(of: two.url)
        #expect(session.takes[1].bytes == 700 && session.takes[1].sha256 == digest)
        #expect(session.takes[1].durationSeconds == 30, "no movie length: the clock between the file's creation and last write")
        #expect(session.endedAt == VideoRules.iso(fixture.clock.date))
        #expect(session.events.last?.kind == "recovered")
        #expect(!FileManager.default.fileExists(atPath: relaunched.takeURL(record.id, 3).path))
        #expect(await relaunched.recoverInterrupted().isEmpty, "nothing is recovered twice")
        #expect(session.manifest?.takes.last?.endedBy == .recovered)
    }

    @Test func recoveryTakesTheLengthFromTheMovieWhenItCanBeRead() async throws {
        let fixture = VideoFixture(movieLength: 3749.24); defer { fixture.cleanup() }
        let record = try fixture.store.begin(settings: VideoFixture.settings, client: "ios/1", location: nil)
        try Data(count: 64).write(to: try fixture.store.openTake(record.id).url)
        let relaunched = VideoSessionStore(directory: fixture.store.directory, now: { fixture.clock.date },
                                           freeSpace: { 50_000_000_000 }, movieDuration: { _ in 3749.24 })
        let take = try #require(await relaunched.recoverInterrupted().first?.takes.first)
        #expect(take.durationSeconds == 3749.2 && take.endedBy == .recovered)
    }

    @Test func recoveryLeavesALiveSessionAloneAndRemovesOneWithNoBytes() async throws {
        let fixture = VideoFixture(); defer { fixture.cleanup() }
        let live = try fixture.store.begin(settings: VideoFixture.settings, client: "ios/1", location: nil)
        try Data(count: 5).write(to: try fixture.store.openTake(live.id).url)
        #expect(await fixture.store.recoverInterrupted().isEmpty)
        #expect(fixture.store.record(live.id)?.phase == .recording)

        let relaunched = VideoSessionStore(directory: fixture.store.directory, now: { fixture.clock.date }, freeSpace: { 50_000_000_000 })
        try FileManager.default.removeItem(at: relaunched.takeURL(live.id, 1))
        #expect(await relaunched.recoverInterrupted().isEmpty)
        #expect(relaunched.record(live.id) == nil, "nothing was recorded: nothing to keep")
    }

    @Test func aConfirmedSessionIsRemovedAfterThirtyDaysAndAnUnsentOneNever() async throws {
        let fixture = VideoFixture(); defer { fixture.cleanup() }
        #expect(VideoSessionStore.retention == 30 * 24 * 3600)
        let sent = try await fixture.session(sizes: [10])
        let unsent = try await fixture.session(sizes: [10])
        let refused = try await fixture.session(sizes: [10])
        let confirmedAt = fixture.clock.date
        fixture.store.change(sent.id) { $0.delivery.deliveredAt = confirmedAt }
        fixture.store.change(refused.id) { $0.delivery.refusal = VideoRefusal(reason: "x", message: "y") }

        fixture.clock.advance(30 * 24 * 3600 - 1)
        fixture.store.removeExpired()
        #expect(fixture.store.record(sent.id) != nil)
        fixture.clock.advance(2)
        fixture.store.removeExpired()
        #expect(fixture.store.record(sent.id) == nil && !FileManager.default.fileExists(atPath: fixture.store.takeURL(sent.id, 1).path))
        fixture.clock.advance(365 * 24 * 3600)
        fixture.store.removeExpired()
        #expect(fixture.store.record(unsent.id) != nil && fixture.store.record(refused.id) != nil)
    }
}

@Suite struct VideoSessionStateTests {
    private func saved(_ change: (inout VideoSessionRecord) -> Void = { _ in }) -> VideoSessionRecord {
        var record = VideoSessionRecord(sessionId: "0123456789abcdef0123456789abcdef", startedAt: "2026-12-22T21:02:11.000Z", client: "c",
                                        location: nil, settings: VideoFixture.settings)
        record.phase = .saved
        record.endedAt = "2026-12-22T22:04:40.000Z"
        record.takes = [1, 2].map { VideoTake(index: $0, bytes: 1000, sha256: "s", startedAt: "t", durationSeconds: 1800, endedBy: .stop) }
        change(&record)
        return record
    }
    private let at = baseDate
    private func claim(_ notBefore: Date? = nil) -> VideoUploadClaim {
        VideoUploadClaim(session: "video", task: 1, step: "take/1", body: nil, since: baseDate, notBefore: notBefore)
    }

    @Test func eachStateReadsInTheWordsOfTheFrame() {
        #expect(saved().state(paired: true, paused: false, progress: nil, now: at) == .saved)
        #expect(saved().state(paired: false, paused: false, progress: nil, now: at) == .waiting(.notPaired))
        #expect(saved().state(paired: true, paused: true, progress: nil, now: at) == .waiting(.pairingRefused))
        #expect(saved { $0.delivery.claim = claim() }.state(paired: true, paused: false, progress: 0.41, now: at) == .sending(0.41))
        #expect(saved { $0.delivery.claim = claim() }.state(paired: true, paused: false, progress: nil, onWiFi: false, now: at) == .waiting(.wifi))
        #expect(saved { $0.delivery.claim = claim() }.state(paired: true, paused: false, progress: 0.2, onWiFi: false, now: at) == .sending(0.2))
        #expect(saved { $0.delivery.claim = claim(); $0.delivery.storedTakes = [1] }.state(paired: true, paused: false, progress: nil, now: at) == .sending(0.5))
        #expect(saved { $0.delivery.claim = claim() }.state(paired: true, paused: false, progress: 1.4, now: at) == .sending(0.99))
        #expect(saved { $0.delivery.lastError = "Your mini did not take it." }.state(paired: true, paused: false, progress: nil, now: at)
                == .waiting(.retrying("Your mini did not take it.")))
        #expect(saved { $0.delivery.claim = claim(baseDate.addingTimeInterval(60)); $0.delivery.lastError = "busy" }
            .state(paired: true, paused: false, progress: nil, now: at) == .waiting(.retrying("busy")))
        #expect(saved { $0.delivery.deliveredAt = baseDate }.state(paired: true, paused: false, progress: nil, now: at) == .sent)
        #expect(saved { $0.delivery.refusal = VideoRefusal(reason: "r", message: "Not wanted.") }
            .state(paired: false, paused: true, progress: nil, now: at) == .refused("Not wanted."))
    }

    @Test func rowsCarryTheFramesWords() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        let now = try #require(VideoRules.date("2026-12-22T21:30:00.000Z"))
        let sending = saved { $0.label = "tennis"; $0.delivery.claim = claim() }
        let untagged = saved { $0.sessionId = "fedcba9876543210fedcba9876543210"; $0.startedAt = "2026-12-21T15:00:00.000Z"; $0.takes.removeLast() }
        let sent = saved { $0.sessionId = "00000000000000000000000000000001"; $0.label = "swim"; $0.startedAt = "2026-12-20T15:00:00.000Z"
            $0.delivery.deliveredAt = baseDate }
        let rows = VideoSessionRow.list([sent, untagged, sending], paired: true, paused: false, progress: [sending.id: 0.419], now: now,
                                        calendar: calendar, locale: Locale(identifier: "en_US"))
        #expect(rows.map(\.title) == ["Tennis · 1 h", "Video session · 30 min", "Swim · 1 h"])
        #expect(rows[0].detail.replacingOccurrences(of: "\u{202F}", with: " ") == "Today, 4:02 PM · 2 KB")
        #expect(rows[0].status == "Sending 41%" && rows[0].progress == 0.419 && !rows[0].canRetry && rows[0].isUndelivered)
        #expect(rows[1].status == "Saved · sends on Wi-Fi" && rows[1].detail.hasPrefix("Yesterday"))
        #expect(rows[2].status == "Sent · kept 30 days" && !rows[2].isUndelivered && !rows[2].isWarning)
    }

    @Test func aRefusedSessionOffersRetryAndAWaitingOneDoesNot() {
        let refused = VideoSessionRow.list([saved { $0.delivery.refusal = VideoRefusal(reason: "r", message: "Your mini is almost out of room.") }],
                                           paired: true, paused: false)[0]
        #expect(refused.canRetry && refused.isWarning && refused.status == "Not sent: Your mini is almost out of room.")
        let waiting = VideoSessionRow.list([saved()], paired: false, paused: false)[0]
        #expect(!waiting.canRetry && waiting.isWarning && waiting.status == "Pair this iPhone to send" && waiting.note != nil)
        let wifi = VideoSessionRow.list([saved { $0.delivery.claim = claim() }], paired: true, paused: false, onWiFi: false)[0]
        #expect(wifi.status == "Waiting for Wi-Fi" && !wifi.isWarning)
    }

    @Test func missedTimeIsTheGapNoTakeCovers() {
        let record = saved { $0.takes = [VideoTake(index: 1, bytes: 1, sha256: "s", startedAt: "t", durationSeconds: 3000, endedBy: .stop)] }
        #expect(record.recordedSeconds == 3000 && abs(record.missedSeconds - 749) < 0.01)
    }
}

@Suite struct VideoMovieLengthTests {
    /// Writes a real two-second QuickTime movie, the way the camera's own files are read back.
    private func movie(at url: URL, seconds: Int) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264,
                                                                           AVVideoWidthKey: 64, AVVideoHeightKey: 64])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                          kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 64])
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<(seconds * 10) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer)
            let pixels = try #require(buffer)
            #expect(adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(frame), timescale: 10)))
        }
        input.markAsFinished()
        await writer.finishWriting()
    }

    @Test func theStoreReadsTheLengthFromARealMovieAndFallsBackWhenItCannot() async throws {
        let fixture = VideoFixture(); defer { fixture.cleanup() }
        let url = fixture.root.appendingPathComponent("two-seconds.mov")
        try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true)
        try await movie(at: url, seconds: 2)
        let length = try #require(await VideoSessionStore.readMovieDuration(url))
        #expect(abs(length - 2.0) < 0.3, "read \(length)")

        let notAMovie = fixture.root.appendingPathComponent("junk.mov")
        try Data(repeating: 7, count: 2048).write(to: notAMovie)
        #expect(await VideoSessionStore.readMovieDuration(notAMovie) == nil)
        #expect(await VideoSessionStore.readMovieDuration(fixture.root.appendingPathComponent("absent.mov")) == nil)
    }
}
