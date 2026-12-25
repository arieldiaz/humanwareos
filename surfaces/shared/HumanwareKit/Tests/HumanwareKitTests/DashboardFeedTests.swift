import Foundation
import Testing
@testable import HumanwareKit

@Suite struct DashboardFeedTests {
    /// Made-up days in the shape `ops/dashboard/dashboard.py` writes; nothing here is anyone's diet.
    static let feed = #"""
    {"schemaVersion":1,"generatedAt":"2026-03-04T18:30:00-08:00","timeZone":"America/Los_Angeles","today":"2026-03-04",
     "trackingStart":"2026-03-03","targets":{"proteinG":120},"extra":{"ignored":true},
     "days":[
      {"day":"2026-03-02","future":false,"official":false,"food":{"count":0,"totals":{"kcal":0,"proteinG":0,"carbsG":0,"fatG":0},
        "energy":{"proteinG":0,"carbsG":0,"fatG":0}},"targets":{},"targetEnergy":{},"burn":null,"sleep":null,"weightKg":null,"workouts":[]},
      {"day":"2026-03-03","future":false,"official":true,"food":{"count":2,"totals":{"kcal":900,"proteinG":80,"carbsG":60,"fatG":40,"alcoholG":10},
        "energy":{"proteinG":320,"carbsG":240,"fatG":360,"alcoholG":70}},"targets":{"proteinG":120},"targetEnergy":{"proteinG":480},
        "burn":{"totalCalories":2650,"activeCalories":610,"steps":9000}},
      {"day":"broken","food":"not a food"},
      {"day":"2026-03-04","future":false,"official":true,"food":{"count":1,"totals":{"kcal":380,"proteinG":52.5,"carbsG":5,"fatG":15},
        "energy":{"proteinG":210,"carbsG":20,"fatG":135}},"targets":{"proteinG":120},"targetEnergy":{"proteinG":480},"burn":null},
      {"day":"2026-03-05","future":true,"official":true,"food":{"count":0,"totals":{"kcal":0,"proteinG":0,"carbsG":0,"fatG":0},
        "energy":{"proteinG":0,"carbsG":0,"fatG":0}},"targets":{"proteinG":120},"targetEnergy":{"proteinG":480},"burn":null}
     ],
     "integrations":[{"id":"apple_health","name":"Apple Health","state":"connected","lastAt":"2026-03-04T08:00:00-08:00","supplies":["calories burned and steps"],"through":null},
                {"id":"oura","name":"Oura","state":"live","lastAt":"2026-03-03T22:30:00-08:00","supplies":["sleep"],"through":"Apple Health"},
                {"id":"broken"},
                {"id":"withings","name":"Withings","state":"no_data","lastAt":null,"supplies":["weight"],"through":"Apple Health"}]}
    """#

    @Test func decodesDaysWithProteinFirstAndSkipsABrokenDay() throws {
        let snapshot = try DashboardSnapshot.decode(Data(Self.feed.utf8))
        #expect(snapshot.today == "2026-03-04")
        #expect(snapshot.days.map(\.day) == ["2026-03-02", "2026-03-03", "2026-03-04", "2026-03-05"])
        let today = try #require(snapshot.todayRow)
        #expect(today.isLogged && today.isOfficial && !today.isFuture)
        #expect(today.calories == 380)
        #expect(today.macros.map(\.kind) == [.protein, .carbs, .fat])
        #expect(today.macros.map(\.calories) == [210, 20, 135])
        #expect(today.protein?.grams == 52.5)
        #expect(today.macroCalories == 365)
        #expect(today.proteinTargetGrams == 120 && today.proteinTargetCalories == 480)
        #expect(today.burnedCalories == nil)
    }

    @Test func alcoholJoinsTheStackOnlyWhenTheFeedCarriesItAndBurnIsRead() throws {
        let snapshot = try DashboardSnapshot.decode(Data(Self.feed.utf8))
        let tuesday = snapshot.days[1]
        #expect(tuesday.macros.map(\.kind) == [.protein, .carbs, .fat, .alcohol])
        #expect(tuesday.macroCalories == 990)
        #expect(tuesday.burnedCalories == 2650)
    }

    @Test func anUnloggedDayIsNotLoggedAndADayBeforeTrackingHasNoTarget() throws {
        let monday = try DashboardSnapshot.decode(Data(Self.feed.utf8)).days[0]
        #expect(!monday.isLogged && !monday.isOfficial)
        #expect(monday.proteinTargetGrams == nil && monday.proteinTargetCalories == nil)
    }

    @Test func readsEachIntegrationWithItsStateWhatItSuppliesAndItsLatestData() throws {
        let rows = try DashboardSnapshot.decode(Data(Self.feed.utf8)).integrations
        #expect(rows.map(\.id) == ["apple_health", "oura", "withings"])
        #expect(rows[0].name == "Apple Health" && rows[0].state == "connected" && rows[0].through == nil)
        #expect(rows[0].lastAt == Date(timeIntervalSince1970: 1_772_640_000))
        #expect(rows[1].state == "live" && rows[1].supplies == ["sleep"] && rows[1].through == "Apple Health")
        #expect(rows[2].state == "no_data" && rows[2].lastAt == nil && rows[2].supplies == ["weight"])
        let older = Self.feed.replacingOccurrences(of: #""integrations":"#, with: #""sources":"#)
        #expect(try DashboardSnapshot.decode(Data(older.utf8)).integrations.isEmpty)
    }

    @Test func readsWhenTheFeedWasBuilt() throws {
        let snapshot = try DashboardSnapshot.decode(Data(Self.feed.utf8))
        #expect(snapshot.generatedAt == Date(timeIntervalSince1970: 1_772_677_800))
    }

    @Test func anUnknownVersionOrAFeedWithoutTodayIsRefused() {
        let newer = Self.feed.replacingOccurrences(of: #""schemaVersion":1"#, with: #""schemaVersion":2"#)
        #expect(throws: DashboardFeedError.unknownVersion(2)) { try DashboardSnapshot.decode(Data(newer.utf8)) }
        let elsewhere = Self.feed.replacingOccurrences(of: #""today":"2026-03-04""#, with: #""today":"2026-04-01""#)
        #expect(throws: DashboardFeedError.noToday) { try DashboardSnapshot.decode(Data(elsewhere.utf8)) }
    }
}
