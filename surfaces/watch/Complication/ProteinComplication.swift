// Builds only in the Xcode project generated from surfaces/ios/project.yml (see README.md).
import HumanwareKit
import SwiftUI
import WidgetKit

/// Protein eaten today as a number inside a gauge filled against the goal.
/// The Watch cannot reach the dashboard feed, so the iPhone relays the numbers
/// and the app leaves them in a Keychain item this reads (`TodayLink`). Until
/// they are for the device's own day it shows a dash and an empty gauge, never
/// yesterday's.
struct ProteinComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: TodayLink.kind, provider: ProteinTimeline()) { entry in
            ProteinComplicationView(glance: entry.glance)
        }
        .configurationDisplayName("Protein")
        .description("Protein eaten today against your goal.")
        .supportedFamilies([.accessoryCircular])
    }
}

struct ProteinTimeline: TimelineProvider {
    struct Entry: TimelineEntry {
        let date: Date
        let glance: WatchTodayUpdate.Glance
    }

    func placeholder(in context: Context) -> Entry { entry(at: .now, from: nil) }

    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        completion(entry(at: .now, from: Self.stored))
    }

    /// Now, and midnight, when today's number stops being today's. The app asks
    /// for a new timeline whenever the iPhone sends a reading.
    func getTimeline(in context: Context, completion: @escaping (WidgetKit.Timeline<Entry>) -> Void) {
        let now = Date()
        let midnight = Calendar.current.startOfDay(for: now.addingTimeInterval(86_400))
        let update = Self.stored
        completion(WidgetKit.Timeline(entries: [entry(at: now, from: update), entry(at: midnight, from: update)], policy: .never))
    }

    private func entry(at date: Date, from update: WatchTodayUpdate?) -> Entry {
        Entry(date: date, glance: WatchTodayUpdate.glance(update, on: TodayGlance.day(of: date, in: .current)))
    }

    /// What the app last stored; nothing while the Watch has not been unlocked since it started.
    private static var stored: WatchTodayUpdate? { try? TodayLink.store.load() }
}

struct ProteinComplicationView: View {
    let glance: WatchTodayUpdate.Glance

    var body: some View {
        Gauge(value: glance.fraction ?? 0) {
            Text("Protein")
        } currentValueLabel: {
            Text(glance.proteinGrams.map { String($0) } ?? "–")
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.5)
        }
        .gaugeStyle(.accessoryCircularCapacity)
        .widgetAccentable()
        .containerBackground(for: .widget) { Color.clear }
        .accessibilityLabel(label)
    }

    private var label: String {
        guard let grams = glance.proteinGrams else { return "Protein today: no number yet" }
        let goal = glance.proteinTargetGrams.map { " of \($0)" } ?? ""
        return "Protein today: \(grams)\(goal) grams"
    }
}
