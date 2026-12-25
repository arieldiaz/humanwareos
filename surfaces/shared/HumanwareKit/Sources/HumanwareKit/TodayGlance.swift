import Foundation

extension DashboardSnapshot {
    /// The copy the last successful read left at `cache`, if it still decodes.
    public static func cached(at cache: URL) -> DashboardSnapshot? {
        (try? Data(contentsOf: cache)).flatMap { try? decode($0) }
    }

    /// Reads the feed and leaves a copy at `cache` for when the private network
    /// is off. The app and its Today widget both read through here, each with
    /// a copy of its own.
    public static func fetch(from endpoint: URL, cache: URL, session: URLSession = .shared) async throws -> DashboardSnapshot {
        var request = URLRequest(url: endpoint, timeoutInterval: 8)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let snapshot = try decode(data)
        try? data.write(to: cache, options: .atomic)
        return snapshot
    }
}

/// What the Today widget shows: protein eaten against its goal, and calories
/// eaten. It rounds the feed's numbers and computes nothing else.
public struct TodayGlance: Sendable, Equatable {
    public struct Eaten: Sendable, Equatable {
        public let proteinGrams: Int
        public let calories: Int
    }

    /// Nil until the feed's day is the device's day, so yesterday's numbers
    /// are never shown as today's.
    public let eaten: Eaten?
    /// The goal last read, kept even when `eaten` is not.
    public let proteinTargetGrams: Int?

    /// `day` is the device's date as `YYYY-MM-DD` (see `day(of:in:)`).
    public init(snapshot: DashboardSnapshot?, day: String) {
        let row = snapshot?.todayRow
        proteinTargetGrams = row?.proteinTargetGrams.map { Int($0.rounded()) }
        if let row, snapshot?.today == day {
            eaten = Eaten(proteinGrams: Int((row.protein?.grams ?? 0).rounded()), calories: Int(row.calories.rounded()))
        } else {
            eaten = nil
        }
    }

    /// Where today is between nothing and the goal, from 0 to 1. Nil without
    /// both numbers; past the goal it stays at 1 while the number keeps counting.
    public var fraction: Double? { Self.fraction(proteinGrams: eaten?.proteinGrams, targetGrams: proteinTargetGrams) }

    /// The same, for the Watch's complication (`WatchTodayUpdate.Glance`).
    public static func fraction(proteinGrams: Int?, targetGrams: Int?) -> Double? {
        guard let proteinGrams, let targetGrams, targetGrams > 0 else { return nil }
        return min(1, max(0, Double(proteinGrams) / Double(targetGrams)))
    }

    /// The date of `instant` in `zone`, in the feed's form.
    public static func day(of instant: Date, in zone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.year, .month, .day], from: instant)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}
