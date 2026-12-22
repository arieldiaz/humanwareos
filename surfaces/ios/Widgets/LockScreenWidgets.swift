// Builds only in the Xcode project (see README.md), not in the Swift package.
import AppIntents
import HumanwareKit
import HumanwareShared
import SwiftUI
import WidgetKit

// The Lock Screen row: two capture circles and Today. Nothing here names a
// color. The Lock Screen draws a widget in one tone and applies its own tint
// (`WidgetRenderingMode.vibrant`), keeping each view's strength, so the faint
// parts are the same ink at a lower opacity and follow whatever the owner's
// Lock Screen is set to.
//
// Compiled for the iPhone simulator and iPhoneOS SDKs, never run on a device.

/// Starts a voice note without opening the app, as its tile of the Home
/// Screen widget does.
struct VoiceLockWidget: Widget {
    var body: some WidgetConfiguration { lockWidget(.voice, "Record a voice note without opening the app.") }
}

/// Opens the app on the camera.
struct PhotoLockWidget: Widget {
    var body: some WidgetConfiguration { lockWidget(.photo, "Take a photo to send to your inbox.") }
}

@MainActor
private func lockWidget(_ action: CaptureAction, _ description: LocalizedStringResource) -> some WidgetConfiguration {
    StaticConfiguration(kind: "humanware.lock.\(action.rawValue)", provider: CaptureTimeline()) { _ in
        LockButton(action: action).containerBackground(.clear, for: .widget)
    }
    .configurationDisplayName(action.title)
    .description(description)
    .supportedFamilies([.accessoryCircular])
}

private struct LockButton: View {
    let action: CaptureAction

    var body: some View {
        if action == .voice {
            Button(intent: StartCaptureIntent()) { WheelFace(action: action) }
                .buttonStyle(.plain)
                .accessibilityHint("Starts recording without opening the app")
                // Where a tap does not reach the button, it opens the app
                // recording, as the Voice Note quick action does.
                .widgetURL(action.link)
        } else {
            WheelFace(action: action).widgetURL(action.link)
        }
    }
}

/// A ship's wheel, faint, with the capture's symbol on its hub. Lengths are in
/// points on a 72-point circle and scale with the widget.
private struct WheelFace: View {
    let action: CaptureAction

    var body: some View {
        GeometryReader { box in
            let unit = min(box.size.width, box.size.height) / 72
            ZStack {
                Circle().stroke(lineWidth: 3 * unit).frame(width: 58 * unit, height: 58 * unit).opacity(0.42)
                Rays(from: 30.5 * unit, to: 32.5 * unit)
                    .stroke(style: StrokeStyle(lineWidth: 3 * unit, lineCap: .round)).opacity(0.42)
                Rays(from: 23 * unit, to: 28 * unit)
                    .stroke(style: StrokeStyle(lineWidth: 2 * unit, lineCap: .round)).opacity(0.3)
                Circle().frame(width: 46 * unit, height: 46 * unit).opacity(0.2)
                Image(systemName: action.symbol)
                    .font(.system(size: (action == .voice ? 25 : 20) * unit, weight: .semibold))
                    .widgetAccentable()
            }
            .frame(width: box.size.width, height: box.size.height)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(action.title)
    }
}

/// Eight even strokes around the centre: the wheel's handles, or its spokes.
private struct Rays: Shape {
    let from: CGFloat
    let to: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        for step in 0..<8 {
            let angle = CGFloat(step) * .pi / 4
            let direction = CGPoint(x: cos(angle), y: sin(angle))
            path.move(to: CGPoint(x: rect.midX + direction.x * from, y: rect.midY + direction.y * from))
            path.addLine(to: CGPoint(x: rect.midX + direction.x * to, y: rect.midY + direction.y * to))
        }
        return path
    }
}

/// Today's protein against its goal, with the calories eaten in the title
/// line: there is a protein goal and no calorie goal. A tap opens the app.
///
/// It draws the copy of the dashboard feed the app saves in the shared
/// container, after trying to read the feed itself, which only answers on the
/// private network. Until the feed's day is the phone's day it shows dashes.
struct TodayLockWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: CaptureWidgetKind.today, provider: TodayTimeline()) { entry in
            TodayView(glance: entry.glance).containerBackground(.clear, for: .widget)
        }
        .configurationDisplayName("Today")
        .description("Protein eaten today against your goal, and calories eaten.")
        .supportedFamilies([.accessoryRectangular])
    }
}

private struct TodayTimeline: TimelineProvider {
    struct Entry: TimelineEntry {
        let date: Date
        let glance: TodayGlance
    }

    func placeholder(in context: Context) -> Entry { entry(at: .now, from: nil) }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (Entry) -> Void) {
        completion(entry(at: .now, from: Self.files.flatMap { DashboardSnapshot.cached(at: $0.cache) }))
    }

    /// Now, and midnight, when today's numbers stop being today's. iOS decides
    /// how often it really asks again; a quarter of an hour is the request.
    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<Entry>) -> Void) {
        Task {
            let files = Self.files
            var snapshot = files.flatMap { DashboardSnapshot.cached(at: $0.cache) }
            if let files, let fresh = try? await DashboardSnapshot.fetch(from: files.feed, cache: files.cache) { snapshot = fresh }
            let now = Date()
            let midnight = Calendar.current.startOfDay(for: now.addingTimeInterval(86_400))
            completion(Timeline(entries: [entry(at: now, from: snapshot), entry(at: midnight, from: snapshot)],
                                policy: .after(min(now.addingTimeInterval(900), midnight))))
        }
    }

    private func entry(at date: Date, from snapshot: DashboardSnapshot?) -> Entry {
        Entry(date: date, glance: TodayGlance(snapshot: snapshot, day: TodayGlance.day(of: date, in: .current)))
    }

    /// The feed and its saved copy, from the extension's own Info.plist.
    private static var files: (feed: URL, cache: URL)? {
        guard let configuration = try? AppConfiguration.current(),
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: configuration.appGroup)
        else { return nil }
        return (configuration.dashboardURL, CaptureEnvironment.dashboardCache(in: container))
    }
}

private struct TodayView: View {
    let glance: TodayGlance

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Text("Today")
                Spacer(minLength: 4)
                Text("\(glance.eaten.map { $0.calories.formatted() } ?? "–") kcal")
            }
            .font(.system(size: 12, weight: .semibold))
            .opacity(0.9)
            Spacer(minLength: 0)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(glance.eaten.map { String($0.proteinGrams) } ?? "–")
                    .font(.system(size: 23, weight: .bold))
                    .widgetAccentable()
                Text("g protein").opacity(0.78)
                Spacer(minLength: 4)
                if let target = glance.proteinTargetGrams { Text(String(target)).opacity(0.78) }
            }
            .font(.system(size: 13, weight: .semibold))
            Spacer(minLength: 0)
            GoalBar(fraction: glance.fraction)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .monospacedDigit()
        .padding(.vertical, 3)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }

    private var label: String {
        guard let eaten = glance.eaten else { return "Today: no numbers yet" }
        let goal = glance.proteinTargetGrams.map { " of \($0)" } ?? ""
        return "Today: \(eaten.proteinGrams)\(goal) grams of protein, \(eaten.calories) calories"
    }
}

/// A bar in three parts, thirds of the goal, with a dot where today is. No dot
/// without today's numbers.
private struct GoalBar: View {
    let fraction: Double?

    var body: some View {
        GeometryReader { box in
            ZStack(alignment: .leading) {
                HStack(spacing: 2) {
                    ForEach(0..<3, id: \.self) { _ in Capsule().opacity(0.2) }
                }
                .frame(height: 7)
                if let fraction {
                    Circle().frame(width: 11, height: 11)
                        .offset(x: (box.size.width - 11) * fraction)
                        .widgetAccentable()
                }
            }
            .frame(height: box.size.height)
        }
        .frame(height: 11)
    }
}
