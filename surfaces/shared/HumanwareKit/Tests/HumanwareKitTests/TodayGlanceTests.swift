import Foundation
import Testing
@testable import HumanwareKit

@Suite struct TodayGlanceTests {
    private func snapshot() throws -> DashboardSnapshot { try DashboardSnapshot.decode(Data(DashboardFeedTests.feed.utf8)) }

    @Test func showsTodayRoundedAgainstTheGoal() throws {
        let glance = TodayGlance(snapshot: try snapshot(), day: "2026-03-04")
        #expect(glance.eaten == TodayGlance.Eaten(proteinGrams: 53, calories: 380))
        #expect(glance.proteinTargetGrams == 120)
        #expect(glance.fraction == 53.0 / 120.0)
    }

    @Test func neverShowsAnotherDaysNumbersAsTodays() throws {
        let glance = TodayGlance(snapshot: try snapshot(), day: "2026-03-05")
        #expect(glance.eaten == nil)
        #expect(glance.proteinTargetGrams == 120)
        #expect(glance.fraction == nil)
    }

    @Test func showsNothingWithoutAFeed() {
        let glance = TodayGlance(snapshot: nil, day: "2026-03-04")
        #expect(glance.eaten == nil)
        #expect(glance.proteinTargetGrams == nil)
    }

    @Test func theMarkerStopsAtTheGoalWhileTheNumberKeepsCounting() throws {
        let over = DashboardFeedTests.feed.replacingOccurrences(of: #""proteinG":52.5"#, with: #""proteinG":131.4"#)
        let glance = TodayGlance(snapshot: try DashboardSnapshot.decode(Data(over.utf8)), day: "2026-03-04")
        #expect(glance.eaten?.proteinGrams == 131)
        #expect(glance.fraction == 1)
    }

    @Test func theDayIsTheDevicesOwn() throws {
        // 18:30 in Los Angeles on 4 March is already 5 March in Madrid.
        let instant = try #require(ISO8601DateFormatter().date(from: "2026-03-04T18:30:00-08:00"))
        #expect(TodayGlance.day(of: instant, in: try #require(TimeZone(identifier: "America/Los_Angeles"))) == "2026-03-04")
        #expect(TodayGlance.day(of: instant, in: try #require(TimeZone(identifier: "Europe/Madrid"))) == "2026-03-05")
    }

    @Test func aCopyThatNoLongerDecodesIsNoCopy() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("today-glance-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(DashboardSnapshot.cached(at: file) == nil)
        try Data(DashboardFeedTests.feed.utf8).write(to: file)
        #expect(DashboardSnapshot.cached(at: file)?.today == "2026-03-04")
        try Data("{".utf8).write(to: file)
        #expect(DashboardSnapshot.cached(at: file) == nil)
    }
}
