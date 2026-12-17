// Builds only in the Xcode project (see README.md), not in the Swift package.
import AppIntents
import SwiftUI
import WidgetKit

/// The Home Screen widget. Voice Note runs the recording intent, as the
/// Capture control does, so recording starts in the app's process without
/// opening the app and the Live Activity shows that it runs. The other three
/// tiles are links, which open the app on the camera, the camera for a meal,
/// or the note field. The small size is Voice Note alone, because a small
/// widget takes one link for its whole face and no others.
///
/// The widget shows nothing that changes, so it reads no shared data and its
/// timeline is one entry that never refreshes.
struct CaptureWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "humanware.capture.widget", provider: CaptureTimeline()) { _ in
            CaptureWidgetView().containerBackground(.background, for: .widget)
        }
        .configurationDisplayName("Capture")
        .description("Record a voice note without opening the app, or open it on the camera, a meal or a note.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

private struct CaptureTimeline: TimelineProvider {
    struct Entry: TimelineEntry { let date: Date }

    func placeholder(in context: Context) -> Entry { Entry(date: .now) }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (Entry) -> Void) {
        completion(Entry(date: .now))
    }

    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<Entry>) -> Void) {
        completion(Timeline(entries: [Entry(date: .now)], policy: .never))
    }
}

private struct CaptureWidgetView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .systemSmall: VoiceTile()
        default:
            HStack(spacing: 8) {
                VoiceTile()
                VStack(spacing: 8) {
                    ForEach([CaptureAction.photo, .meal, .note], id: \.self) { OpenRow(action: $0) }
                }
            }
        }
    }
}

/// The one primary action: the label's own color as the fill, so it leads in
/// light and dark alike without a color of its own.
private struct VoiceTile: View {
    var body: some View {
        Button(intent: StartCaptureIntent()) {
            VStack(spacing: 6) {
                Image(systemName: "mic.fill").font(.system(size: 30, weight: .semibold))
                Text(CaptureAction.voice.title).font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(.background)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.primary).widgetAccentable())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Starts recording without opening the app")
    }
}

private struct OpenRow: View {
    let action: CaptureAction

    var body: some View {
        Link(destination: action.link) {
            Label(action.title, systemImage: action.symbol)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .foregroundStyle(.primary)
    }
}
