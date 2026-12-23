import Foundation
import Testing
@testable import HumanwareKit

@Suite struct WatchTodayTests {
    private func snapshot() throws -> DashboardSnapshot { try DashboardSnapshot.decode(Data(DashboardFeedTests.feed.utf8)) }

    @Test func isBuiltFromTheFeedsTodayAndRoundedLikeTheLockScreen() throws {
        let update = try #require(WatchTodayUpdate(snapshot: try snapshot()))
        #expect(update.day == "2026-03-04")
        #expect(update.proteinGrams == 53)
        #expect(update.proteinTargetGrams == 120)
        #expect(update.generatedAt == (try snapshot()).generatedAt)
    }

    @Test func travelsAsAPropertyList() throws {
        let update = WatchTodayUpdate(day: "2026-03-04", proteinGrams: 96, proteinTargetGrams: 180,
                                      generatedAt: Date(timeIntervalSince1970: 1_772_000_000))
        #expect(WatchTodayUpdate(userInfo: update.userInfo) == update)
        #expect(update.userInfo.keys.allSatisfy { $0.hasPrefix("humanware.today.") })
        // What WatchConnectivity and the Keychain item can carry.
        let data = try PropertyListSerialization.data(fromPropertyList: update.userInfo, format: .binary, options: 0)
        let list = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        #expect(WatchTodayUpdate(userInfo: list) == update)
        #expect(WatchTodayUpdate(propertyListData: try #require(update.propertyListData)) == update)
    }

    @Test func aGoalOrATimeMayBeMissing() {
        let update = WatchTodayUpdate(day: "2026-03-04", proteinGrams: 0, proteinTargetGrams: nil, generatedAt: nil)
        #expect(WatchTodayUpdate(userInfo: update.userInfo) == update)
    }

    @Test func malformedInputIsRejected() {
        let good = WatchTodayUpdate(day: "2026-03-04", proteinGrams: 96, proteinTargetGrams: 180, generatedAt: nil).userInfo
        #expect(WatchTodayUpdate(userInfo: nil) == nil)
        #expect(WatchTodayUpdate(userInfo: [:]) == nil)
        #expect(WatchTodayUpdate(userInfo: good.merging(["humanware.today.day": "yesterday"]) { $1 }) == nil)
        #expect(WatchTodayUpdate(userInfo: good.merging(["humanware.today.day": "2026-3-4"]) { $1 }) == nil)
        #expect(WatchTodayUpdate(userInfo: good.merging(["humanware.today.day": 20260304]) { $1 }) == nil)
        #expect(WatchTodayUpdate(userInfo: good.merging(["humanware.today.proteinGrams": "96"]) { $1 }) == nil)
        #expect(WatchTodayUpdate(userInfo: good.merging(["humanware.today.proteinGrams": 96.5]) { $1 }) == nil)
        #expect(WatchTodayUpdate(userInfo: good.merging(["humanware.today.proteinGrams": -1]) { $1 }) == nil)
        #expect(WatchTodayUpdate(userInfo: good.merging(["humanware.today.proteinTargetGrams": "180"]) { $1 }) == nil)
        #expect(WatchTodayUpdate(userInfo: good.merging(["humanware.today.generatedAt": "now"]) { $1 }) == nil)
        // Another payload on the same channel is not an update.
        #expect(WatchTodayUpdate(userInfo: ["humanware.credential": Data()]) == nil)
        #expect(WatchTodayUpdate(propertyListData: Data("not a property list".utf8)) == nil)
    }

    @Test func aFeedReadAgainIsTheSameReadingUntilANumberMoves() {
        let first = WatchTodayUpdate(day: "2026-03-04", proteinGrams: 96, proteinTargetGrams: 180, generatedAt: Date(timeIntervalSince1970: 1))
        let later = WatchTodayUpdate(day: "2026-03-04", proteinGrams: 96, proteinTargetGrams: 180, generatedAt: Date(timeIntervalSince1970: 2))
        let more = WatchTodayUpdate(day: "2026-03-04", proteinGrams: 120, proteinTargetGrams: 180, generatedAt: Date(timeIntervalSince1970: 2))
        #expect(first != later)
        #expect(first.isSameReading(as: later))
        #expect(!first.isSameReading(as: more))
    }

    @Test func drawsTheNumberOnlyOnTheDeviceDay() {
        let update = WatchTodayUpdate(day: "2026-03-04", proteinGrams: 96, proteinTargetGrams: 180, generatedAt: nil)
        let today = WatchTodayUpdate.glance(update, on: "2026-03-04")
        #expect(today.proteinGrams == 96)
        #expect(today.fraction == 96.0 / 180.0)
        // After midnight, or in another time zone than the feed's: dashes, goal kept, no fill.
        let tomorrow = WatchTodayUpdate.glance(update, on: "2026-03-05")
        #expect(tomorrow.proteinGrams == nil)
        #expect(tomorrow.proteinTargetGrams == 180)
        #expect(tomorrow.fraction == nil)
        #expect(WatchTodayUpdate.glance(nil, on: "2026-03-04") == WatchTodayUpdate.Glance(proteinGrams: nil, proteinTargetGrams: nil))
    }

    @Test func withoutAGoalThereIsANumberAndNoFill() {
        let update = WatchTodayUpdate(day: "2026-03-04", proteinGrams: 96, proteinTargetGrams: nil, generatedAt: nil)
        let glance = WatchTodayUpdate.glance(update, on: "2026-03-04")
        #expect(glance.proteinGrams == 96)
        #expect(glance.fraction == nil)
    }

    @Test func theGaugeStopsAtTheGoalWhileTheNumberKeepsCounting() {
        let update = WatchTodayUpdate(day: "2026-03-04", proteinGrams: 205, proteinTargetGrams: 180, generatedAt: nil)
        let glance = WatchTodayUpdate.glance(update, on: "2026-03-04")
        #expect(glance.proteinGrams == 205)
        #expect(glance.fraction == 1)
    }
}
