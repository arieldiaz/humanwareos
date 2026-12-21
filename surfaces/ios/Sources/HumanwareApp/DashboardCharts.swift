import Charts
import HumanwareKit
import SwiftUI

/// The home screen's two charts: today's calories stacked by macro, and the
/// same stack for each day of the week. Protein is the bottom of every stack,
/// so its top reads against the dotted protein target; a solid line marks what
/// the day burned. Meaning never rests on color alone: the legend names each
/// part with its number, and each line carries its label.
struct DashboardSection: View {
    @Bindable var model: DashboardModel

    var body: some View {
        if let snapshot = model.snapshot, let today = snapshot.todayRow {
            VStack(alignment: .leading, spacing: 18) {
                if model.isStale { StaleNotice(sampledAt: snapshot.generatedAt) }
                TodayEnergy(day: today, burnNote: snapshot.burnNote)
                WeekEnergy(days: snapshot.week, today: snapshot.today)
            }
        } else {
            ContentUnavailableView("No dashboard yet", systemImage: "chart.bar",
                                   description: Text("It loads on your private network and is kept for when you are off it."))
                .frame(maxWidth: .infinity)
        }
    }
}

extension MacroAmount.Kind {
    /// One hue per macro, lighter in the dark. Protein takes the Life blue.
    func color(_ scheme: ColorScheme) -> Color {
        let dark = scheme == .dark
        return switch self {
        case .protein: Color(hex: dark ? "5AA6E6" : "287CC7")
        case .carbs: Color(hex: dark ? "9CC2A2" : "5E8A66")
        case .fat: Color(hex: dark ? "E3C55A" : "B38A12")
        case .alcohol: Color(hex: dark ? "B9A8D6" : "7A62A8")
        }
    }
}

extension DashboardSnapshot {
    /// Why no calories-burned line is drawn, or nil when one is.
    var burnNote: String? {
        switch burnState {
        case nil: nil
        case "not_connected": "\((burnImporter ?? "source").capitalized) is not connected, so no burned line yet."
        case "waiting": "Connected; no burned calories have arrived yet."
        default: "No burned calories in the log yet."
        }
    }
}

private func whole(_ value: Double) -> String { value.rounded().formatted(.number.precision(.fractionLength(0))) }

/// The top of a calorie axis: headroom above the tallest thing drawn, so a line is never the top edge.
private func ceiling(_ values: [Double?]) -> Double {
    max(values.compactMap { $0 }.max() ?? 0, 400) * 1.15
}

private struct TodayEnergy: View {
    let day: DashboardDay
    let burnNote: String?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Today").font(.headline)
                Spacer()
                Text(whole(day.calories)).font(.title2.bold()).monospacedDigit()
                Text("kcal").font(.subheadline).foregroundStyle(.secondary)
            }
            HStack(alignment: .top, spacing: 16) {
                chart.frame(width: 124, height: 176)
                legend
            }
            if let burnNote { Text(burnNote).font(.footnote).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .contain)
    }

    private var chart: some View {
        Chart {
            ForEach(day.macros) { macro in
                BarMark(x: .value("Day", "Today"), y: .value("Calories", macro.calories), width: .ratio(0.62))
                    .foregroundStyle(macro.kind.color(scheme))
            }
            if let target = day.proteinTargetCalories {
                RuleMark(y: .value("Protein target", target))
                    .lineStyle(StrokeStyle(lineWidth: 2, dash: [2, 4])).foregroundStyle(Color.primary)
            }
            if let burned = day.burnedCalories {
                RuleMark(y: .value("Burned", burned)).lineStyle(StrokeStyle(lineWidth: 2)).foregroundStyle(Color.secondary)
            }
        }
        .chartYScale(domain: 0...ceiling([day.macroCalories, day.proteinTargetCalories, day.burnedCalories]))
        .chartXAxis(.hidden)
        .chartYAxis { AxisMarks(position: .leading) }
        .accessibilityLabel(summary)
    }

    private var legend: some View {
        VStack(alignment: .leading, spacing: 9) {
            // Top of the stack first, as it is drawn.
            ForEach(day.macros.reversed()) { macro in
                LegendRow(swatch: .fill(macro.kind.color(scheme)), name: macro.kind.label,
                          value: "\(whole(macro.grams)) g", detail: "\(whole(macro.calories)) kcal")
            }
            Divider()
            if let grams = day.proteinTargetGrams, let protein = day.protein {
                let left = grams - protein.grams
                LegendRow(swatch: .dotted, name: "Protein target", value: "\(whole(grams)) g",
                          detail: left > 0 ? "\(whole(left)) g to go" : "\(whole(-left)) g over")
            }
            LegendRow(swatch: .line, name: "Burned", value: day.burnedCalories.map { "\(whole($0)) kcal" } ?? "no data", detail: nil)
            if !day.isLogged { Text("Nothing logged yet today.").font(.footnote).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var summary: String {
        let parts = day.macros.map { "\($0.kind.label) \(whole($0.grams)) grams, \(whole($0.calories)) calories" }
        let target = day.proteinTargetGrams.map { "Protein target \(whole($0)) grams." } ?? ""
        let burned = day.burnedCalories.map { "Burned \(whole($0)) calories." } ?? "No burned calories."
        return "Today, \(whole(day.calories)) calories logged. \(parts.joined(separator: ". ")). \(target) \(burned)"
    }
}

private struct WeekEnergy: View {
    let days: [DashboardDay]
    let today: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("This week").font(.headline)
                Spacer()
                Text("\(logged.count) of \(elapsed.count) day\(elapsed.count == 1 ? "" : "s") logged")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            chart.frame(height: 164)
            HStack(spacing: 14) {
                ForEach(kinds, id: \.self) { kind in
                    Label { Text(kind.label) } icon: { Swatch(style: .fill(kind.color(scheme))) }
                }
                Label { Text("Target") } icon: { Swatch(style: .dotted) }
                Label { Text("Burned") } icon: { Swatch(style: .line) }
            }
            .font(.caption).foregroundStyle(.secondary).labelStyle(TightLabel())
        }
        .accessibilityElement(children: .contain)
    }

    private var elapsed: [DashboardDay] { days.filter { !$0.isFuture } }
    private var logged: [DashboardDay] { elapsed.filter(\.isLogged) }
    private var kinds: [MacroAmount.Kind] { MacroAmount.Kind.allCases.filter { kind in days.contains { $0.macros.contains { $0.kind == kind && $0.calories > 0 } } || kind != .alcohol } }

    private var chart: some View {
        Chart {
            ForEach(days) { day in
                ForEach(day.isLogged ? day.macros : []) { macro in
                    BarMark(x: .value("Day", Self.label(day.day)), y: .value("Calories", macro.calories), width: .ratio(0.62))
                        .foregroundStyle(macro.kind.color(scheme))
                        .opacity(day.isOfficial ? 1 : 0.45)
                }
                // Every day keeps its place on the axis, logged or not.
                if !day.isLogged { BarMark(x: .value("Day", Self.label(day.day)), y: .value("Calories", 0)) }
                if let burned = day.burnedCalories {
                    RectangleMark(x: .value("Day", Self.label(day.day)), yStart: .value("Burned", burned - band), yEnd: .value("Burned", burned + band),
                                  width: .ratio(0.9)).foregroundStyle(Color.secondary)
                }
            }
            if let target = days.last(where: { $0.proteinTargetCalories != nil })?.proteinTargetCalories {
                RuleMark(y: .value("Protein target", target))
                    .lineStyle(StrokeStyle(lineWidth: 2, dash: [2, 4])).foregroundStyle(Color.primary)
                    .annotation(position: .top, alignment: .trailing, spacing: 2) {
                        Text("protein \(whole(days.last?.proteinTargetGrams ?? 0)) g").font(.caption2.weight(.semibold))
                    }
            }
        }
        .chartYScale(domain: 0...top)
        .chartYAxis { AxisMarks(position: .leading) }
        .chartXAxis {
            AxisMarks { value in
                AxisValueLabel {
                    if let text = value.as(String.self) {
                        Text(text).fontWeight(text == Self.label(today) ? .bold : .regular)
                            .foregroundStyle(text == Self.label(today) ? .primary : .secondary)
                    }
                }
            }
        }
        .accessibilityLabel(summary)
    }

    private var top: Double {
        ceiling(days.flatMap { [$0.isLogged ? $0.macroCalories : nil, $0.proteinTargetCalories, $0.burnedCalories] })
    }

    /// Half the height of a burned tick, in calories, so it reads as a line at any scale.
    private var band: Double { top * 0.006 }

    /// "Mo 21": two letters of the weekday and the day of the month.
    static func label(_ day: String) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        let format = Date.ISO8601FormatStyle(timeZone: calendar.timeZone).year().month().day()
        guard let date = try? format.parse(day) else { return day }
        let symbols = ["Su", "Mo", "Tu", "We", "Th", "Fr", "Sa"]
        return "\(symbols[calendar.component(.weekday, from: date) - 1]) \(calendar.component(.day, from: date))"
    }

    private var summary: String {
        let rows = elapsed.map { day in
            day.isLogged ? "\(Self.label(day.day)): \(whole(day.calories)) calories, \(whole(day.protein?.grams ?? 0)) grams protein"
                + (day.burnedCalories.map { ", burned \(whole($0))" } ?? "")
                : "\(Self.label(day.day)): nothing logged"
        }
        return "This week by day. " + rows.joined(separator: ". ")
    }
}

/// What a legend entry looks like on the chart: a filled part of the stack, the dotted target, or the solid burned line.
private enum SwatchStyle {
    case fill(Color), dotted, line
}

private struct Swatch: View {
    let style: SwatchStyle

    var body: some View {
        switch style {
        case .fill(let color):
            RoundedRectangle(cornerRadius: 3).fill(color).frame(width: 12, height: 12)
        case .dotted:
            Line().stroke(Color.primary, style: StrokeStyle(lineWidth: 2, dash: [2, 3])).frame(width: 16, height: 12)
        case .line:
            Line().stroke(Color.secondary, style: StrokeStyle(lineWidth: 2)).frame(width: 16, height: 12)
        }
    }

    private struct Line: Shape {
        func path(in rect: CGRect) -> Path {
            Path { $0.move(to: CGPoint(x: rect.minX, y: rect.midY)); $0.addLine(to: CGPoint(x: rect.maxX, y: rect.midY)) }
        }
    }
}

private struct LegendRow: View {
    let swatch: SwatchStyle
    let name: String
    let value: String
    let detail: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Swatch(style: swatch).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.caption).foregroundStyle(.secondary)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(value).font(.subheadline.weight(.semibold)).monospacedDigit()
                    if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).monospacedDigit() }
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct TightLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.icon; configuration.title }
    }
}
