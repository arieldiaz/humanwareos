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

/// One integration: Apple Health itself, or an app or device that writes through it (Oura, Apple Watch, Withings, OMRON).
public struct DashboardIntegration: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    /// In the feed's words: `connected` or `not_connected` for Apple Health; `live` or `no_data` for the others.
    public let state: String
    /// The latest data the log holds from it; for Apple Health, the last import.
    public let lastAt: Date?
    /// What it supplies, or what it is for until its data arrives.
    public let supplies: [String]
    /// `Apple Health` when that is how its data arrives.
    public let through: String?
}

public enum DashboardFeedError: Error, Sendable, Equatable {
    case unknownVersion(Int?)
    case noToday
}

/// The decoded dashboard feed (`ops/dashboard` in the framework): today, the week around it, and where the data comes from.
public struct DashboardSnapshot: Sendable, Equatable {
    public let today: String
    public let generatedAt: Date?
    /// Oldest first, whole weeks, ending on the Sunday of the current week.
    public let days: [DashboardDay]
    /// Each integration, in the feed's order.
    public let integrations: [DashboardIntegration]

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
        let integrations = (wire.integrations ?? []).compactMap(\.value).map { row in
            DashboardIntegration(id: row.id, name: row.name, state: row.state, lastAt: row.lastAt.flatMap(ThreadSnapshot.parseDate),
                                 supplies: row.supplies ?? [], through: row.through)
        }
        return DashboardSnapshot(today: wire.today, generatedAt: wire.generatedAt.flatMap(ThreadSnapshot.parseDate), days: days,
                                 integrations: integrations)
    }

    private struct Wire: Decodable {
        var schemaVersion: Int?
        var generatedAt: String?
        var today: String
        var days: [Lossy<WireDay>]?
        var integrations: [Lossy<WireIntegration>]?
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

    private struct WireIntegration: Decodable {
        var id: String
        var name: String
        var state: String
        var lastAt: String?
        var supplies: [String]?
        var through: String?
    }

    /// Decodes an element or nothing, so one bad day cannot sink the feed.
    private struct Lossy<Value: Decodable>: Decodable {
        var value: Value?
        init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
    }
}
