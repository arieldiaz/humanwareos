import Foundation

/// One macro's share of a day: its grams and the calories those grams supply.
public struct MacroAmount: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable, CaseIterable {
        case protein = "proteinG", carbs = "carbsG", fat = "fatG", alcohol = "alcoholG"

        public var label: String {
            switch self {
            case .protein: "Protein"
            case .carbs: "Carbs"
            case .fat: "Fat"
            case .alcohol: "Alcohol"
            }
        }
    }

    public let kind: Kind
    public let grams: Double
    public let calories: Double
    public var id: String { kind.rawValue }
}

/// One day of the dashboard feed. Every number arrives computed; nothing here adds food up.
public struct DashboardDay: Sendable, Equatable, Identifiable {
    /// `YYYY-MM-DD` in the instance's time zone.
    public let day: String
    public let isFuture: Bool
    /// False for days before tracking began: kept for interest, drawn muted.
    public let isOfficial: Bool
    /// Food entries logged. Zero means unknown, not nothing eaten.
    public let entries: Int
    /// Calories as logged, from labels and estimates.
    public let calories: Double
    /// Protein first, so a stack built in this order has protein at the bottom.
    public let macros: [MacroAmount]
    public let proteinTargetGrams: Double?
    /// The protein target on a calorie axis.
    public let proteinTargetCalories: Double?
    /// What the day burned, when a source supplies it.
    public let burnedCalories: Double?

    public var id: String { day }
    public var isLogged: Bool { entries > 0 }
    public var protein: MacroAmount? { macros.first { $0.kind == .protein } }
    /// The height of the day's stack: the calories its macros supply.
    public var macroCalories: Double { macros.reduce(0) { $0 + $1.calories } }
}

public enum DashboardFeedError: Error, Sendable, Equatable {
    case unknownVersion(Int?)
    case noToday
}

/// The decoded dashboard feed (`ops/dashboard` in the framework): today, the week around it, and why a line is missing.
public struct DashboardSnapshot: Sendable, Equatable {
    public let today: String
    public let generatedAt: Date?
    /// Oldest first, whole weeks, ending on the Sunday of the current week.
    public let days: [DashboardDay]
    /// Why there is no calories-burned line, in the feed's words: `not_connected`, `waiting`, `empty`, or nil when there is one source of it.
    public let burnState: String?
    public let burnImporter: String?

    public var todayRow: DashboardDay? { days.first { $0.day == today } }
    /// Monday to Sunday of the current week.
    public var week: [DashboardDay] { Array(days.suffix(7)) }

    public static func decode(_ data: Data) throws -> DashboardSnapshot {
        let wire = try JSONDecoder().decode(Wire.self, from: data)
        guard wire.schemaVersion == 1 else { throw DashboardFeedError.unknownVersion(wire.schemaVersion) }
        let days = (wire.days ?? []).compactMap(\.value).map { day in
            let energy = day.food.energy ?? [:]
            let macros = MacroAmount.Kind.allCases.compactMap { kind -> MacroAmount? in
                guard let calories = energy[kind.rawValue] else { return nil }
                return MacroAmount(kind: kind, grams: day.food.totals[kind.rawValue] ?? 0, calories: calories)
            }
            return DashboardDay(day: day.day, isFuture: day.future ?? false, isOfficial: day.official ?? false,
                                entries: day.food.count, calories: day.food.totals["kcal"] ?? 0, macros: macros,
                                proteinTargetGrams: day.targets?[MacroAmount.Kind.protein.rawValue],
                                proteinTargetCalories: day.targetEnergy?[MacroAmount.Kind.protein.rawValue],
                                burnedCalories: day.burn?.totalCalories)
        }
        guard days.contains(where: { $0.day == wire.today }) else { throw DashboardFeedError.noToday }
        let burn = (wire.sources ?? []).compactMap(\.value).first { $0.id == "burn" }
        return DashboardSnapshot(today: wire.today, generatedAt: wire.generatedAt.flatMap(ThreadSnapshot.parseDate), days: days,
                                 burnState: burn?.state == "live" ? nil : burn?.state, burnImporter: burn?.importer)
    }

    private struct Wire: Decodable {
        var schemaVersion: Int?
        var generatedAt: String?
        var today: String
        var days: [Lossy<WireDay>]?
        var sources: [Lossy<WireSource>]?
    }

    private struct WireDay: Decodable {
        var day: String
        var future: Bool?
        var official: Bool?
        var food: WireFood
        var targets: [String: Double]?
        var targetEnergy: [String: Double]?
        var burn: WireBurn?
    }

    private struct WireFood: Decodable {
        var count: Int
        var totals: [String: Double]
        var energy: [String: Double]?
    }

    private struct WireBurn: Decodable {
        var totalCalories: Double?
    }

    private struct WireSource: Decodable {
        var id: String
        var state: String
        var importer: String?
    }

    /// Decodes an element or nothing, so one bad day cannot sink the feed.
    private struct Lossy<Value: Decodable>: Decodable {
        var value: Value?
        init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
    }
}
