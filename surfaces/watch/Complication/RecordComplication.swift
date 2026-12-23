// Builds only in the Xcode project generated from surfaces/ios/project.yml (see README.md).
import SwiftUI
import WidgetKit

@main
struct HumanwareComplications: WidgetBundle {
    var body: some Widget {
        RecordComplication()
        ProteinComplication()
    }
}

/// The Watch's one-press capture: a complication that opens the app on its
/// record screen and starts recording. A complication cannot start the
/// microphone itself: watchOS starts a background audio session only from the
/// app in the foreground, so the tap opens the app with recording requested.
struct RecordComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "humanware.record", provider: Timeline()) { _ in RecordComplicationView() }
            .configurationDisplayName("Record")
            .description("Opens recording a voice note for your inbox.")
            .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryInline, .accessoryRectangular])
    }
}

/// Nothing changes, so there is one entry that never expires.
struct Timeline: TimelineProvider {
    func placeholder(in context: Context) -> Entry { Entry(date: .now) }
    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) { completion(Entry(date: .now)) }
    func getTimeline(in context: Context, completion: @escaping (WidgetKit.Timeline<Entry>) -> Void) {
        completion(WidgetKit.Timeline(entries: [Entry(date: .now)], policy: .never))
    }

    struct Entry: TimelineEntry { let date: Date }
}

struct RecordComplicationView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        content
            .widgetURL(RecordLink.url)
            .containerBackground(for: .widget) { Color.clear }
            .accessibilityLabel("Record a voice note")
    }

    @ViewBuilder private var content: some View {
        switch family {
        case .accessoryCorner:
            Image(systemName: "mic.fill").font(.title2).widgetLabel("Record")
        case .accessoryInline:
            Label("Record", systemImage: "mic.fill")
        case .accessoryRectangular:
            Label("Record a note", systemImage: "mic.fill").font(.headline)
        default:
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: "mic.fill").font(.title2)
            }
        }
    }
}
