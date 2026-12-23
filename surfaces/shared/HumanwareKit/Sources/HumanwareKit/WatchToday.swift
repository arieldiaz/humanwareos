import Foundation

/// Today's protein as the iPhone relays it to the Watch, which cannot reach the
/// dashboard feed (it answers only on the private network). The numbers are the
/// feed's, rounded by `TodayGlance`; nothing here adds anything up. Travels as a
/// property list on WatchConnectivity's user info.
public struct WatchTodayUpdate: Sendable, Equatable {
    /// The feed's day, `YYYY-MM-DD` in the instance's time zone.
    public let day: String
    public let proteinGrams: Int
    public let proteinTargetGrams: Int?
    /// When the feed was generated, if it said.
    public let generatedAt: Date?

    public init(day: String, proteinGrams: Int, proteinTargetGrams: Int?, generatedAt: Date?) {
        self.day = day
        self.proteinGrams = proteinGrams
        self.proteinTargetGrams = proteinTargetGrams
        self.generatedAt = generatedAt
    }

    /// The feed's own today. Nil when the feed has no row for it.
    public init?(snapshot: DashboardSnapshot) {
        let glance = TodayGlance(snapshot: snapshot, day: snapshot.today)
        guard let eaten = glance.eaten else { return nil }
        self.init(day: snapshot.today, proteinGrams: eaten.proteinGrams, proteinTargetGrams: glance.proteinTargetGrams,
                  generatedAt: snapshot.generatedAt)
    }

    /// The same reading: what the Watch would draw. A feed read again a minute
    /// later differs only in `generatedAt`, which is not worth a transfer.
    public func isSameReading(as other: WatchTodayUpdate) -> Bool {
        day == other.day && proteinGrams == other.proteinGrams && proteinTargetGrams == other.proteinTargetGrams
    }

    private enum Key {
        static let day = "humanware.today.day"
        static let protein = "humanware.today.proteinGrams"
        static let target = "humanware.today.proteinTargetGrams"
        static let generatedAt = "humanware.today.generatedAt"
    }

    /// The property list for `WCSession.transferUserInfo(_:)`.
    public var userInfo: [String: Any] {
        var info: [String: Any] = [Key.day: day, Key.protein: proteinGrams]
        if let proteinTargetGrams { info[Key.target] = proteinTargetGrams }
        if let generatedAt { info[Key.generatedAt] = generatedAt }
        return info
    }

    /// Nil for anything that is not a well-formed update, including a user info
    /// that is not about today at all.
    public init?(userInfo: [String: Any]?) {
        guard let userInfo, let day = userInfo[Key.day] as? String, Self.isDay(day),
              let protein = userInfo[Key.protein] as? Int, protein >= 0 else { return nil }
        var target: Int?
        if let raw = userInfo[Key.target] {
            guard let value = raw as? Int, value >= 0 else { return nil }
            target = value
        }
        var generatedAt: Date?
        if let raw = userInfo[Key.generatedAt] {
            guard let value = raw as? Date else { return nil }
            generatedAt = value
        }
        self.init(day: day, proteinGrams: protein, proteinTargetGrams: target, generatedAt: generatedAt)
    }

    private static func isDay(_ text: String) -> Bool {
        text.wholeMatch(of: /\d{4}-\d{2}-\d{2}/) != nil
    }

    /// The update as stored on the Watch for the complication.
    var propertyListData: Data? { try? PropertyListSerialization.data(fromPropertyList: userInfo, format: .binary, options: 0) }

    init?(propertyListData data: Data) {
        guard let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        self.init(userInfo: list)
    }

    /// What the complication draws: the protein number only if `update` is for
    /// `day` (the device's day), so yesterday's is never shown as today's, and
    /// the goal as last read.
    public struct Glance: Sendable, Equatable {
        public let proteinGrams: Int?
        public let proteinTargetGrams: Int?

        /// Where today is between nothing and the goal, from 0 to 1; nil without both numbers.
        public var fraction: Double? { TodayGlance.fraction(proteinGrams: proteinGrams, targetGrams: proteinTargetGrams) }
    }

    public static func glance(_ update: WatchTodayUpdate?, on day: String) -> Glance {
        Glance(proteinGrams: update.flatMap { $0.day == day ? $0.proteinGrams : nil }, proteinTargetGrams: update?.proteinTargetGrams)
    }
}

/// The one Keychain item through which the Watch app hands the complication its
/// latest update: the complication is another process, and an App Group cannot
/// be attached without the developer portal (`surfaces/ios/README.md`). Both
/// name the Watch app's own access group; readable after the first unlock,
/// on this device only. Needs a signed Watch build with that group.
public struct WatchTodayStore: Sendable {
    private let item: KeychainItem

    public init(accessGroup: String?) {
        item = KeychainItem(service: "humanware.watch-today", accessGroup: accessGroup)
    }

    /// The stored update; nil when none was stored or it no longer decodes.
    public func load() throws -> WatchTodayUpdate? {
        try item.load().flatMap { WatchTodayUpdate(propertyListData: $0) }
    }

    public func save(_ update: WatchTodayUpdate) throws {
        guard let data = update.propertyListData else { return }
        try item.save(data)
    }
}
