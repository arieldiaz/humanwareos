import Foundation
import Testing
@testable import TimeTracking

let cooking = TagChoice(category: "Health", detail: "Cooking")
let walk = TagChoice(category: "Health", detail: "Walk")
let deepWork = TagChoice(category: "Work", detail: "Deep work")
let other = TagChoice(category: "Other")

/// A tag log over a real SQLite file whose clock the test moves by hand.
final class TagHarness {
    let folder = Folder()
    let store: ActivityStore
    let log: TagLog
    var now = t0

    init(device: String = "Test Mac") throws {
        store = try ActivityStore(directory: folder.url, timeZone: eastern)
        let box = ClockBox()
        clock = box
        log = TagLog(store: store, device: device, clock: { box.now })
    }

    let clock: ClockBox
    func advance(_ seconds: Double) { clock.now = clock.now.addingTimeInterval(seconds) }
    func tags() throws -> [ContextTag] { try store.tags() }
}

final class ClockBox { var now = t0 }

@Suite struct TagRuleTests {
    @Test func startingATagWritesARunningRow() throws {
        let h = try TagHarness()
        let tag = try h.log.start(cooking, note: "  pasta  ")
        let rows = try h.tags()
        #expect(rows.count == 1)
        #expect(rows[0] == tag)
        #expect(rows[0].start == t0)
        #expect(rows[0].end == nil)
        #expect(rows[0].device == "Test Mac")
        #expect(rows[0].category == "Health")
        #expect(rows[0].detail == "Cooking")
        #expect(rows[0].note == "pasta")
        #expect(rows[0].source == "menu")
        #expect(try h.log.running()?.id == tag.id)
    }

    @Test func aCategoryWithoutDetailsStoresNullDetail() throws {
        let h = try TagHarness()
        try h.log.start(other)
        #expect(try h.store.scalar("SELECT detail IS NULL FROM context") == "1")
        #expect(try h.log.running()?.name == "Other")
    }

    @Test func anEmptyNoteIsStoredAsNull() throws {
        let h = try TagHarness()
        try h.log.start(cooking, note: "   ")
        #expect(try h.store.scalar("SELECT note IS NULL FROM context") == "1")
        try h.log.addRange(walk, from: at(-3600), to: at(-1800), note: "")
        #expect(try h.store.scalar("SELECT count(*) FROM context WHERE note IS NULL") == "2")
    }

    @Test func startingATagEndsTheRunningOneAtTheSameInstant() throws {
        let h = try TagHarness()
        try h.log.start(cooking)
        h.advance(600)
        try h.log.start(walk)
        let rows = try h.tags()
        #expect(rows.count == 2)
        #expect(rows[0].end == at(600))
        #expect(rows[1].start == at(600))
        #expect(rows[1].end == nil)
        #expect(try h.store.scalar("SELECT count(*) FROM context WHERE end_ts IS NULL") == "1")
    }

    @Test func atMostOneTagRunsPerDeviceButDevicesAreIndependent() throws {
        let h = try TagHarness()
        try h.log.start(cooking)
        let laptop = TagLog(store: h.store, device: "Laptop", clock: { t0 })
        try laptop.start(walk)
        #expect(try h.store.scalar("SELECT count(*) FROM context WHERE end_ts IS NULL") == "2")
        h.advance(60)
        try h.log.start(deepWork)
        #expect(try laptop.running()?.name == "Walk")
        #expect(try h.log.running()?.name == "Deep work")
    }

    @Test func stopEndsTheRunningTagNow() throws {
        let h = try TagHarness()
        try h.log.start(cooking)
        h.advance(2520)
        let stopped = try h.log.stop()
        #expect(stopped.end == at(2520))
        #expect(try h.tags()[0].end == at(2520))
        #expect(try h.log.running() == nil)
    }

    @Test func stopWithNothingRunningIsRefused() throws {
        let h = try TagHarness()
        #expect(throws: TagError.self) { try h.log.stop() }
        #expect(throws: TagError.self) { try h.log.stop(at: at(-10)) }
    }

    @Test func stopAtEndsTheTagAtAnEarlierTime() throws {
        let h = try TagHarness()
        try h.log.start(cooking)
        h.advance(7200)
        try h.log.stop(at: at(3000))
        #expect(try h.tags()[0].end == at(3000))
    }

    @Test func stopAtMustBeAfterTheStartAndNotInTheFuture() throws {
        let h = try TagHarness()
        try h.log.start(cooking)
        h.advance(600)
        #expect(throws: TagError.self) { try h.log.stop(at: at(0)) }
        #expect(throws: TagError.self) { try h.log.stop(at: at(-60)) }
        #expect(throws: TagError.self) { try h.log.stop(at: at(601)) }
        #expect(try h.log.running() != nil)
        try h.log.stop(at: at(600))
        #expect(try h.tags()[0].end == at(600))
    }

    @Test func aRunningTagSurvivesLockSleepAndRelaunch() throws {
        let h = try TagHarness()
        try h.log.start(cooking)
        // The activity tracker sees the Mac lock, sleep and wake underneath the tag.
        let tracker = ActivityTracker(store: h.store, settings: TrackerSettings(), device: "Test Mac", source: FakeSource(), clock: { t0 })
        try tracker.record(reading(locked: true), at: at(5))
        try tracker.record(reading(asleep: true), at: at(10))
        try tracker.record(reading(), at: at(4000))
        tracker.stop()
        #expect(try h.log.running()?.end == nil)
        // A relaunch is a new store and a new log over the same file.
        let again = try ActivityStore(directory: h.folder.url, timeZone: eastern)
        let relaunched = TagLog(store: again, device: "Test Mac", clock: { at(9000) })
        #expect(try relaunched.running()?.name == "Cooking")
        #expect(try again.tags().count == 1)
    }

    @Test func aFailedStartLeavesTheRunningTagRunning() throws {
        let h = try TagHarness()
        try h.log.start(cooking)
        try h.store.run("DROP TABLE context")
        #expect(throws: (any Error).self) { try h.log.start(walk) }
        try h.store.run("""
            CREATE TABLE context (id INTEGER PRIMARY KEY AUTOINCREMENT, start_ts TEXT NOT NULL, end_ts TEXT,
            device TEXT NOT NULL, category TEXT NOT NULL, detail TEXT, note TEXT, source TEXT)
            """)
        #expect(try h.tags().isEmpty)
    }
}

@Suite struct TagRangeTests {
    @Test func aRangeIsInsertedClosedWithSourceRange() throws {
        let h = try TagHarness()
        h.advance(7200)
        let tag = try h.log.addRange(cooking, from: at(1000), to: at(3400), note: "dinner")
        let rows = try h.tags()
        #expect(rows == [tag])
        #expect(rows[0].start == at(1000))
        #expect(rows[0].end == at(3400))
        #expect(rows[0].source == "range")
        #expect(rows[0].note == "dinner")
        #expect(try h.log.running() == nil)
    }

    @Test func theEndMustBeAfterTheStart() throws {
        let h = try TagHarness()
        h.advance(7200)
        #expect(throws: TagError.self) { try h.log.addRange(cooking, from: at(100), to: at(100)) }
        #expect(throws: TagError.self) { try h.log.addRange(cooking, from: at(200), to: at(100)) }
        #expect(try h.tags().isEmpty)
    }

    @Test func theEndMayNotBeInTheFuture() throws {
        let h = try TagHarness()
        #expect(throws: TagError.self) { try h.log.addRange(cooking, from: at(-600), to: at(1)) }
        try h.log.addRange(cooking, from: at(-600), to: at(0))
        #expect(try h.tags().count == 1)
    }

    @Test func aRangeMayNotExceedTwentyFourHours() throws {
        let h = try TagHarness()
        h.advance(3 * 86_400)
        #expect(throws: TagError.self) { try h.log.addRange(cooking, from: at(0), to: at(86_401)) }
        try h.log.addRange(cooking, from: at(0), to: at(86_400))
        #expect(try h.tags().count == 1)
    }

    @Test func rangesOverlapTheRunningTagAndEachOtherAndChangeNoRow() throws {
        let h = try TagHarness()
        try h.log.start(deepWork)
        h.advance(7200)
        let before = try h.tags()
        try h.log.addRange(cooking, from: at(600), to: at(3000))
        try h.log.addRange(walk, from: at(1800), to: at(4000))
        let rows = try h.tags()
        #expect(rows.count == 3)
        #expect(rows[0] == before[0])
        #expect(rows[0].end == nil)
        #expect(try h.log.running()?.name == "Deep work")
    }
}

@Suite struct RecentTagTests {
    @Test func theLastFiveDistinctTagsNewestFirst() throws {
        let h = try TagHarness()
        let names = ["A", "B", "C", "D", "E", "F", "G"].map { TagChoice(category: "Cat", detail: $0) }
        for choice in names + [names[2], names[0]] {
            try h.log.start(choice)
            h.advance(60)
        }
        #expect(try h.log.recent().map(\.name) == ["A", "C", "G", "F", "E"])
    }

    @Test func rangesCountByWhenTheyStartedAndDetaillessTagsAreDistinct() throws {
        let h = try TagHarness()
        h.advance(7200)
        try h.log.start(other)
        try h.log.addRange(cooking, from: at(100), to: at(200))
        try h.log.addRange(walk, from: at(3000), to: at(3100))
        // Newest start first: the running tag (7200), then the range at 3000, then 100.
        #expect(try h.log.recent() == [other, walk, cooking])
    }

    @Test func anEmptyTableHasNoRecentTags() throws {
        let h = try TagHarness() // kept alive: its folder goes with it
        #expect(try h.log.recent().isEmpty)
    }
}

@Suite struct TagDisplayTests {
    @Test func elapsedTimeIsHoursAndMinutesRoundedDown() {
        let tag = ContextTag(start: t0, device: "d", category: "Health", detail: "Cooking", source: "menu")
        #expect(tag.elapsedText(at: at(0)) == "0:00")
        #expect(tag.elapsedText(at: at(59)) == "0:00")
        #expect(tag.elapsedText(at: at(42 * 60 + 30)) == "0:42")
        #expect(tag.elapsedText(at: at(3600 + 5 * 60)) == "1:05")
        #expect(tag.elapsedText(at: at(-30)) == "0:00")
    }

    @Test func statusLineNamesTheDetailElseTheCategory() {
        let cookingTag = ContextTag(start: t0, device: "d", category: "Health", detail: "Cooking", source: "menu")
        let otherTag = ContextTag(start: t0, device: "d", category: "Other", source: "menu")
        #expect(cookingTag.statusLine(at: at(42 * 60)) == "Cooking · 0:42")
        #expect(otherTag.statusLine(at: at(60)) == "Other · 0:01")
        #expect(cooking.label == "Health › Cooking")
        #expect(other.label == "Other")
    }
}

@Suite struct CategoriesFileTests {
    @Test func aMissingFileIsCreatedWithGenericDefaults() throws {
        let folder = Folder()
        let url = TimeTrackingLocation.categoriesURL(in: folder.url)
        #expect(url.lastPathComponent == "categories.json")
        let loaded = TagCatalog.load(from: url)
        #expect(loaded.problem == nil)
        #expect(loaded.categories == TagCatalog.defaults)
        #expect((5...7).contains(TagCatalog.defaults.count))
        let health = try #require(TagCatalog.defaults.first { $0.category == "Health" })
        #expect(["Workout", "Walk", "Cooking"].allSatisfy(health.details.contains))
        #expect(TagCatalog.defaults.contains { $0.details.isEmpty })
        let written = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]]
        #expect(written?.count == TagCatalog.defaults.count)
        #expect(written?.first?["category"] as? String == "Work")
        // And what it wrote reads back the same.
        #expect(TagCatalog.load(from: url).categories == TagCatalog.defaults)
    }

    @Test func aPresentFileIsNeverOverwrittenAndEmptyDetailsAreAllowed() throws {
        let folder = Folder()
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        let url = TimeTrackingLocation.categoriesURL(in: folder.url)
        let original = #"[{"category":"Craft","details":["Wood"," Clay ",""]},{"category":"Rest","details":[]},{"category":"Misc"}]"#
        try original.write(to: url, atomically: true, encoding: .utf8)
        let loaded = TagCatalog.load(from: url)
        #expect(loaded.problem == nil)
        #expect(loaded.categories == [TagCategory(category: "Craft", details: ["Wood", "Clay"]),
                                      TagCategory(category: "Rest"), TagCategory(category: "Misc")])
        #expect(try String(contentsOf: url, encoding: .utf8) == original)
    }

    @Test func aMalformedFileYieldsDefaultsAndAProblemAndIsLeftAlone() throws {
        for bad in ["{ not json", #"{"category":"Work"}"#, "[]", #"[{"details":["x"]}]"#, #"[{"category":"  "}]"#, #"["Work"]"#] {
            let folder = Folder()
            try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
            let url = TimeTrackingLocation.categoriesURL(in: folder.url)
            try bad.write(to: url, atomically: true, encoding: .utf8)
            let loaded = TagCatalog.load(from: url)
            #expect(loaded.problem != nil, "\(bad)")
            #expect(loaded.categories == TagCatalog.defaults)
            #expect(try String(contentsOf: url, encoding: .utf8) == bad)
        }
    }

    @Test func editsShowOnTheNextRead() throws {
        let folder = Folder()
        let url = TimeTrackingLocation.categoriesURL(in: folder.url)
        _ = TagCatalog.load(from: url)
        try #"[{"category":"Only","details":["One"]}]"#.write(to: url, atomically: true, encoding: .utf8)
        #expect(TagCatalog.load(from: url).categories == [TagCategory(category: "Only", details: ["One"])])
    }

    @Test func aCategoryOffersItsDetailsOrItself() {
        #expect(TagCategory(category: "Health", details: ["Walk"]).choices == [walk])
        #expect(TagCategory(category: "Other").choices == [other])
    }
}

@Suite struct ContextExportTests {
    @Test func exportsTheContextTableWithTheActivityConventions() throws {
        let h = try TagHarness()
        h.advance(7200)
        try h.log.addRange(TagChoice(category: "Health", detail: "Cooking"), from: at(0), to: at(600), note: #"pasta, "fresh""#)
        try h.log.start(other)
        let csv = try h.store.exportContextCSV(from: at(-60), to: at(10_000))
        let lines = csv.components(separatedBy: "\r\n")
        #expect(lines[0] == "id,start_ts,end_ts,device,category,detail,note,source")
        #expect(lines[1] == "1,2026-11-29T19:53:20-05:00,2026-11-29T20:03:20-05:00,Test Mac,Health,Cooking,\"pasta, \"\"fresh\"\"\",range")
        #expect(lines[2] == "2,2026-11-29T21:53:20-05:00,,Test Mac,Other,,,menu")
        #expect(csv.hasSuffix("\r\n"))
    }

    @Test func filtersByOverlapAndKeepsARunningTagInEveryLaterRange() throws {
        let h = try TagHarness()
        h.advance(100_000)
        try h.log.addRange(cooking, from: at(0), to: at(600))
        try h.log.addRange(walk, from: at(5000), to: at(5600))
        try h.log.start(deepWork)
        let later = try h.store.exportContextCSV(from: at(5500), to: at(200_000))
        #expect(!later.contains("Cooking"))
        #expect(later.contains("Walk"))
        #expect(later.contains("Deep work"))
        let empty = try h.store.exportContextCSV(from: at(-5000), to: at(-1000))
        #expect(empty == "id,start_ts,end_ts,device,category,detail,note,source\r\n")
    }
}
