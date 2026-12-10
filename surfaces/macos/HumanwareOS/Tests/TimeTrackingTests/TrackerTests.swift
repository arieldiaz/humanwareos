import Foundation
import Testing
@testable import TimeTracking

let t0 = Date(timeIntervalSince1970: 1_796_000_000) // whole second, so stored timestamps round-trip exactly
let eastern = TimeZone(secondsFromGMT: -5 * 3600)!

/// A temporary data folder, removed when the test is done.
final class Folder {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("TimeTrackingTests-\(UUID().uuidString)", isDirectory: true)
    deinit { try? FileManager.default.removeItem(at: url) }
}

struct FakeSource: ActivitySource {
    var reading = ActivityReading()
    func read(excluding: Set<String>) -> ActivityReading { reading }
}

/// Records what the tracker told the source to leave alone.
final class SpySource: ActivitySource {
    var reading = ActivityReading(bundleId: "com.apple.Safari", appName: "Safari", windowTitle: "Home")
    var excluded: Set<String> = []
    func read(excluding: Set<String>) -> ActivityReading { excluded = excluding; return reading }
}

func reading(_ bundle: String = "com.apple.Safari", _ name: String = "Safari", title: String? = "Home",
             idle: Double = 0, locked: Bool = false, asleep: Bool = false) -> ActivityReading {
    ActivityReading(bundleId: bundle, appName: name, windowTitle: title, idleSeconds: idle, isLocked: locked, isAsleep: asleep)
}

func at(_ seconds: Double) -> Date { t0.addingTimeInterval(seconds) }

/// A tracker over a real SQLite file in a temporary folder.
struct Harness {
    let folder = Folder()
    let store: ActivityStore
    let tracker: ActivityTracker

    init(settings: TrackerSettings = TrackerSettings()) throws {
        store = try ActivityStore(directory: folder.url, timeZone: eastern)
        tracker = ActivityTracker(store: store, settings: settings, device: "Test Mac", source: FakeSource(), clock: { t0 })
    }

    func spans() throws -> [ActivitySpan] { try store.spans() }
}

@Suite struct SpanTests {
    @Test func equalSamplesExtendOneSpan() throws {
        let h = try Harness()
        for second in stride(from: 0.0, through: 20, by: 5) { try h.tracker.record(reading(), at: at(second)) }
        let spans = try h.spans()
        #expect(spans.count == 1)
        #expect(spans[0].start == at(0))
        #expect(spans[0].end == at(20))
        #expect(spans[0].state == .active)
        #expect(spans[0].device == "Test Mac")
        #expect(spans[0].bundleId == "com.apple.Safari")
        #expect(spans[0].appName == "Safari")
        #expect(spans[0].windowTitle == "Home")
    }

    @Test func aDifferentApplicationClosesTheSpanAtTheNewSample() throws {
        let h = try Harness()
        try h.tracker.record(reading(), at: at(0))
        try h.tracker.record(reading(), at: at(5))
        try h.tracker.record(reading("com.apple.Terminal", "Terminal", title: "zsh"), at: at(10))
        try h.tracker.record(reading("com.apple.Terminal", "Terminal", title: "zsh"), at: at(15))
        let spans = try h.spans()
        #expect(spans.count == 2)
        #expect(spans[0].end == at(10))
        #expect(spans[1].start == at(10))
        #expect(spans[1].end == at(15))
        #expect(spans[1].appName == "Terminal")
    }

    @Test func aDifferentTitleInTheSameApplicationIsANewSpan() throws {
        let h = try Harness()
        try h.tracker.record(reading(title: "Inbox"), at: at(0))
        try h.tracker.record(reading(title: "Calendar"), at: at(5))
        let spans = try h.spans()
        #expect(spans.map(\.windowTitle) == ["Inbox", "Calendar"])
        #expect(spans[0].end == at(5))
    }

    @Test func aMissingTitleIsStoredAsNullAndExtends() throws {
        let h = try Harness()
        try h.tracker.record(reading(title: nil), at: at(0))
        try h.tracker.record(reading(title: nil), at: at(5))
        let spans = try h.spans()
        #expect(spans.count == 1)
        #expect(spans[0].windowTitle == nil)
    }

    @Test func aGapOfMoreThanThreeIntervalsStartsANewSpan() throws {
        let h = try Harness() // sampleSeconds 5, so 15 seconds is the limit
        try h.tracker.record(reading(), at: at(0))
        try h.tracker.record(reading(), at: at(15)) // exactly three intervals: still the same span
        #expect(try h.spans().count == 1)
        try h.tracker.record(reading(), at: at(31)) // 16 seconds after the last sample
        let spans = try h.spans()
        #expect(spans.count == 2)
        #expect(spans[0].end == at(15)) // not stretched over the gap
        #expect(spans[1].start == at(31))
    }

    @Test func aGapKeepsTheOldSpanEndEvenWhenTheNextSampleDiffers() throws {
        let h = try Harness()
        try h.tracker.record(reading(), at: at(0))
        try h.tracker.record(reading("com.apple.Terminal", "Terminal"), at: at(600))
        let spans = try h.spans()
        #expect(spans[0].end == at(0))
        #expect(spans[1].start == at(600))
    }

    @Test func stoppingStartsFreshInsteadOfStretching() throws {
        let h = try Harness()
        try h.tracker.record(reading(), at: at(0))
        h.tracker.stop()
        try h.tracker.record(reading(), at: at(5))
        #expect(try h.spans().count == 2)
    }
}

@Suite struct StateTests {
    @Test func idleBeginsAtTheLastInputNotAtDetection() throws {
        let h = try Harness() // idleSeconds 180
        for second in stride(from: 0.0, through: 175, by: 5) { try h.tracker.record(reading(idle: 0), at: at(second)) }
        // At t=185 the Mac has had no input for 181 seconds, so input stopped at t=4.
        try h.tracker.record(reading(idle: 181), at: at(185))
        try h.tracker.record(reading(idle: 186), at: at(190))
        let spans = try h.spans()
        #expect(spans.count == 2)
        #expect(spans[0].state == .active)
        #expect(spans[0].start == at(0))
        #expect(spans[0].end == at(4))
        #expect(spans[1].state == .idle)
        #expect(spans[1].start == at(4))
        #expect(spans[1].end == at(190))
        #expect(spans[1].appName == "Safari") // the application stays on an idle span
    }

    @Test func belowTheThresholdStaysActive() throws {
        let h = try Harness()
        try h.tracker.record(reading(idle: 0), at: at(0))
        try h.tracker.record(reading(idle: 179), at: at(5))
        #expect(try h.spans().map(\.state) == [.active])
    }

    @Test func returningFromIdleOpensANewActiveSpan() throws {
        let h = try Harness()
        try h.tracker.record(reading(idle: 0), at: at(0))
        try h.tracker.record(reading(idle: 200), at: at(205))
        try h.tracker.record(reading(idle: 0), at: at(210))
        let spans = try h.spans()
        #expect(spans.map(\.state) == [.active, .idle, .active])
        #expect(spans[1].end == at(210))
        #expect(spans[2].start == at(210))
    }

    @Test func idleNeverReachesBackBeforeTheSpanItReplaces() throws {
        let h = try Harness()
        try h.tracker.record(reading(idle: 0), at: at(0))
        // The Mac has been idle longer than we have been tracking: the active span never really was.
        try h.tracker.record(reading(idle: 5000), at: at(5))
        let spans = try h.spans()
        #expect(spans.count == 1)
        #expect(spans[0].state == .idle)
        #expect(spans[0].start == at(0))
    }

    @Test func idleFoundWithoutAnActiveSpanStartsAtTheSample() throws {
        let h = try Harness()
        try h.tracker.record(reading(idle: 900), at: at(0))
        let spans = try h.spans()
        #expect(spans.count == 1)
        #expect(spans[0].state == .idle)
        #expect(spans[0].start == at(0))
    }

    @Test func lockedOutranksIdleAndDropsTheTitle() throws {
        let h = try Harness()
        try h.tracker.record(reading(idle: 0), at: at(0))
        try h.tracker.record(reading("com.apple.loginwindow", "loginwindow", title: "Secret", idle: 500, locked: true), at: at(5))
        let spans = try h.spans()
        #expect(spans.map(\.state) == [.active, .locked])
        #expect(spans[1].windowTitle == nil)
        #expect(spans[1].appName == "loginwindow")
        #expect(spans[0].end == at(5))
    }

    @Test func asleepEndsAtTheWakeSampleNotTheSleepSample() throws {
        let h = try Harness()
        try h.tracker.record(reading(idle: 0), at: at(0))
        try h.tracker.record(reading(asleep: true), at: at(10)) // the will-sleep notification
        try h.tracker.record(reading(idle: 0), at: at(3610)) // the wake notification
        let spans = try h.spans()
        #expect(spans.map(\.state) == [.active, .asleep, .active])
        #expect(spans[1].start == at(10))
        #expect(spans[1].end == at(3610))
        #expect(spans[2].start == at(3610))
    }
}

@Suite struct PrivacyTests {
    @Test func anExcludedApplicationKeepsItsNameAndLosesItsTitle() throws {
        let h = try Harness()
        try h.tracker.record(reading("com.1password.1password", "1Password", title: "Bank login — hunter2"), at: at(0))
        try h.tracker.record(reading("com.apple.Safari", "Safari", title: "Home"), at: at(5))
        let spans = try h.spans()
        #expect(spans[0].appName == "1Password")
        #expect(spans[0].bundleId == "com.1password.1password")
        #expect(spans[0].windowTitle == "excluded")
        #expect(spans[1].windowTitle == "Home")
    }

    @Test func anExcludedApplicationWithoutATitleIsStillMarkedExcluded() throws {
        let h = try Harness()
        try h.tracker.record(reading("com.bitwarden.desktop", "Bitwarden", title: nil), at: at(0))
        #expect(try h.spans()[0].windowTitle == "excluded")
    }

    @Test func titlesInsideAnExcludedApplicationDoNotSplitTheSpan() throws {
        let h = try Harness()
        try h.tracker.record(reading("com.1password.1password", "1Password", title: "A"), at: at(0))
        try h.tracker.record(reading("com.1password.1password", "1Password", title: "B"), at: at(5))
        #expect(try h.spans().count == 1)
    }

    @Test func theSourceIsToldWhichApplicationsToNeverReadTitlesFor() throws {
        let h = Folder()
        let store = try ActivityStore(directory: h.url, timeZone: eastern)
        var settings = TrackerSettings()
        settings.excludeBundleIds = ["com.example.secret"]
        let spy = SpySource()
        let tracker = ActivityTracker(store: store, settings: settings, device: "Test Mac", source: spy, clock: { t0 })
        tracker.tick()
        #expect(spy.excluded == ["com.example.secret"])
        #expect(try store.spans().count == 1)
    }

    @Test func shippedExcludeListNamesTheCommonPasswordManagers() {
        let defaults = TrackerSettings.defaultExcludeBundleIds
        for id in ["com.1password.1password", "com.agilebits.onepassword7", "com.apple.keychainaccess", "com.apple.Passwords",
                   "com.bitwarden.desktop", "com.lastpass.LastPass", "com.dashlane.dashlanephonefinal"] {
            #expect(defaults.contains(id))
        }
    }
}

@Suite struct StoreTests {
    @Test func createsBothTablesInWALModeAndWritesOnlyActivity() throws {
        let h = try Harness()
        try h.tracker.record(reading(), at: at(0))
        #expect(try h.store.scalar("PRAGMA journal_mode") == "wal")
        #expect(try h.store.scalar("SELECT count(*) FROM sqlite_master WHERE name IN ('activity', 'context')") == "2")
        #expect(try h.store.scalar("SELECT count(*) FROM context") == "0")
        #expect(try h.store.scalar("SELECT count(*) FROM activity") == "1")
    }

    @Test func timestampsAreISO8601WithANumericOffset() throws {
        let h = try Harness()
        try h.tracker.record(reading(), at: at(0))
        let stored = try h.store.scalar("SELECT start_ts FROM activity")
        #expect(stored == "2026-11-29T19:53:20-05:00")
    }

    @Test func theOpenSpanEndIsWrittenAtEverySample() throws {
        let h = try Harness()
        try h.tracker.record(reading(), at: at(0))
        try h.tracker.record(reading(), at: at(5))
        #expect(try h.store.scalar("SELECT end_ts FROM activity") == "2026-11-29T19:53:25-05:00")
    }

    @Test func aCrashLeavesTheLastSpanEndingAtItsLastSample() throws {
        let folder = Folder()
        do {
            let store = try ActivityStore(directory: folder.url, timeZone: eastern)
            let tracker = ActivityTracker(store: store, settings: TrackerSettings(), device: "Test Mac", source: FakeSource(), clock: { t0 })
            try tracker.record(reading(), at: at(0))
            try tracker.record(reading("com.apple.Terminal", "Terminal"), at: at(5))
            try tracker.record(reading("com.apple.Terminal", "Terminal"), at: at(10))
            try tracker.record(reading("com.apple.Terminal", "Terminal"), at: at(15))
            // Nothing is closed, flushed or released: a second connection stands in for the next launch.
            let reopened = try ActivityStore(directory: folder.url, timeZone: eastern)
            let spans = try reopened.spans()
            #expect(spans.count == 2)
            #expect(spans[1].start == at(5))
            #expect(spans[1].end == at(15))
            withExtendedLifetime(store) {}
        }
    }

    @Test func aNewTrackerAfterARestartStartsANewSpan() throws {
        let folder = Folder()
        let first = try ActivityStore(directory: folder.url, timeZone: eastern)
        let one = ActivityTracker(store: first, settings: TrackerSettings(), device: "Test Mac", source: FakeSource(), clock: { t0 })
        try one.record(reading(), at: at(0))
        try one.record(reading(), at: at(5))
        let second = try ActivityStore(directory: folder.url, timeZone: eastern)
        let two = ActivityTracker(store: second, settings: TrackerSettings(), device: "Test Mac", source: FakeSource(), clock: { t0 })
        try two.record(reading(), at: at(10))
        let spans = try second.spans()
        #expect(spans.count == 2)
        #expect(spans[0].end == at(5))
    }
}

@Suite struct SettingsTests {
    @Test func aMissingFileIsCreatedWithTheDefaults() throws {
        let folder = Folder()
        let url = TimeTrackingLocation.settingsURL(in: folder.url)
        let loaded = TrackerSettings.load(from: url)
        #expect(loaded.problem == nil)
        #expect(loaded.settings.idleSeconds == 180)
        #expect(loaded.settings.sampleSeconds == 5)
        #expect(loaded.settings.excludeBundleIds.contains("com.1password.1password"))
        let written = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        #expect(written?["idleSeconds"] as? Int == 180)
        #expect(written?["sampleSeconds"] as? Int == 5)
        #expect((written?["excludeBundleIds"] as? [String])?.count == TrackerSettings.defaultExcludeBundleIds.count)
    }

    @Test func aPresentFileIsNeverOverwrittenAndUnknownKeysSurvive() throws {
        let folder = Folder()
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        let url = TimeTrackingLocation.settingsURL(in: folder.url)
        let original = #"{"idleSeconds": 60, "exportFolder": "/Users/x/Sync", "excludeBundleIds": ["com.example.vault"], "futureKey": {"a": [1, 2]}}"#
        try original.write(to: url, atomically: true, encoding: .utf8)
        let loaded = TrackerSettings.load(from: url)
        #expect(loaded.problem == nil)
        #expect(loaded.settings.idleSeconds == 60)
        #expect(loaded.settings.sampleSeconds == 5) // missing key: the default, not written back
        #expect(loaded.settings.excludeBundleIds == ["com.example.vault"])
        #expect(try String(contentsOf: url, encoding: .utf8) == original)
    }

    @Test func anUnreadableFileFallsBackToDefaultsAndIsLeftAlone() throws {
        let folder = Folder()
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        let url = TimeTrackingLocation.settingsURL(in: folder.url)
        try "{ not json".write(to: url, atomically: true, encoding: .utf8)
        let loaded = TrackerSettings.load(from: url)
        #expect(loaded.problem != nil)
        #expect(loaded.settings == TrackerSettings())
        #expect(try String(contentsOf: url, encoding: .utf8) == "{ not json")
    }

    @Test func nonsenseValuesFallBackToDefaults() throws {
        let folder = Folder()
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        let url = TimeTrackingLocation.settingsURL(in: folder.url)
        try #"{"idleSeconds": 0, "sampleSeconds": -3}"#.write(to: url, atomically: true, encoding: .utf8)
        let loaded = TrackerSettings.load(from: url)
        #expect(loaded.settings.idleSeconds == 180)
        #expect(loaded.settings.sampleSeconds == 5)
    }

    @Test func aCustomIdleThresholdAndSampleIntervalChangeTheRules() throws {
        var settings = TrackerSettings()
        settings.idleSeconds = 15
        settings.sampleSeconds = 10
        let h = try Harness(settings: settings)
        try h.tracker.record(reading(), at: at(0))
        try h.tracker.record(reading(), at: at(30)) // exactly three intervals of 10
        try h.tracker.record(reading(idle: 20), at: at(35)) // input stopped at t=15
        let spans = try h.spans()
        #expect(spans.map(\.state) == [.active, .idle])
        #expect(spans[0].end == at(15))
    }
}

@Suite struct ExportTests {
    @Test func quotesCommasQuotesAndLineBreaksPerRFC4180() throws {
        let h = try Harness()
        try h.tracker.record(reading("com.example.a", "Name, with comma", title: #"He said "hi""#), at: at(0))
        try h.tracker.record(reading("com.example.b", "B", title: "two\nlines"), at: at(5))
        try h.tracker.record(reading("com.example.c", "C", title: nil), at: at(10))
        let csv = try h.store.exportActivityCSV(from: at(-60), to: at(60))
        let lines = csv.components(separatedBy: "\r\n")
        #expect(lines[0] == "id,start_ts,end_ts,device,state,app_bundle_id,app_name,window_title,url,domain")
        #expect(lines[1] == "1,2026-11-29T19:53:20-05:00,2026-11-29T19:53:25-05:00,Test Mac,active,com.example.a,\"Name, with comma\",\"He said \"\"hi\"\"\",,")
        #expect(csv.contains("\"two\nlines\""))
        #expect(lines[3].hasSuffix("com.example.c,C,,,"))
        #expect(csv.hasSuffix("\r\n"))
    }

    @Test func exportsOnlySpansOverlappingTheRange() throws {
        let h = try Harness()
        for (second, id) in [(0.0, "a"), (5, "a"), (10, "b"), (15, "b"), (20, "b"), (25, "c"), (30, "c")] {
            try h.tracker.record(reading("com.example.\(id)", id.uppercased()), at: at(second))
        }
        // a is 0...10, b is 10...25, c is 25...30.
        let csv = try h.store.exportActivityCSV(from: at(22), to: at(100))
        #expect(csv.contains("com.example.b"))
        #expect(csv.contains("com.example.c"))
        #expect(!csv.contains("com.example.a"))
        let empty = try h.store.exportActivityCSV(from: at(1000), to: at(2000))
        #expect(empty == "id,start_ts,end_ts,device,state,app_bundle_id,app_name,window_title,url,domain\r\n")
    }

    @Test func comparesInstantsSoRowsWithDifferentOffsetsFilterCorrectly() throws {
        let folder = Folder()
        let newYork = try ActivityStore(directory: folder.url, timeZone: eastern)
        let one = ActivityTracker(store: newYork, settings: TrackerSettings(), device: "Test Mac", source: FakeSource(), clock: { t0 })
        try one.record(reading("com.example.a", "A"), at: at(0))
        // The same file later written from another time zone (a trip).
        let tokyo = try ActivityStore(directory: folder.url, timeZone: TimeZone(secondsFromGMT: 9 * 3600)!)
        let two = ActivityTracker(store: tokyo, settings: TrackerSettings(), device: "Test Mac", source: FakeSource(), clock: { t0 })
        try two.record(reading("com.example.b", "B"), at: at(100))
        let csv = try tokyo.exportActivityCSV(from: at(50), to: at(150))
        #expect(csv.contains("com.example.b"))
        #expect(csv.contains("+09:00"))
        #expect(!csv.contains("com.example.a"))
    }
}
