// Builds only in the Xcode project (see README.md), not in the Swift package.
import AppIntents
import SwiftUI
import WidgetKit

/// The Home Screen widget: the four captures, in either size. Voice Note runs
/// the recording intent, as the Capture control does, so recording starts in
/// the app's process without opening the app and the Live Activity shows that
/// it runs. The other three tiles are links, which open the app on the camera,
/// the camera for a meal, or the note field. The medium size leads with Voice
/// Note beside the other three as rows; the small size is the same four as a
/// two-by-two grid, each tile a symbol over one word.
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
        case .systemSmall:
            Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                GridRow {
                    VoiceTile(compact: true)
                    OpenTile(action: .photo)
                }
                GridRow {
                    OpenTile(action: .meal)
                    OpenTile(action: .note)
                }
            }
        default:
            HStack(spacing: 8) {
                VoiceTile(compact: false)
                VStack(spacing: 8) {
                    ForEach([CaptureAction.photo, .meal, .note], id: \.self) { OpenRow(action: $0) }
                }
            }
        }
    }
}

private extension CaptureAction {
    /// One word, for a tile a quarter of the small widget.
    var shortTitle: String {
        switch self {
        case .photo: "Photo"
        case .voice: "Voice"
        case .meal: "Meal"
        case .note: "Note"
        }
    }
}

/// A tile's face: the symbol over the title, or over one word in the small widget.
private struct TileFace: View {
    let action: CaptureAction
    let symbol: String
    let compact: Bool

    var body: some View {
        VStack(spacing: compact ? 4 : 6) {
            Image(systemName: symbol).font(.system(size: compact ? 22 : 30, weight: .semibold))
            Text(compact ? action.shortTitle : action.title)
                .font((compact ? Font.caption : .subheadline).weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(action.title)
    }
}

/// The one primary action: the label's own color as the fill, so it leads in
/// light and dark alike without a color of its own.
private struct VoiceTile: View {
    let compact: Bool

    var body: some View {
        Button(intent: StartCaptureIntent()) {
            TileFace(action: .voice, symbol: "mic.fill", compact: compact)
                .foregroundStyle(.background)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.primary).widgetAccentable())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Starts recording without opening the app")
    }
}

/// One of the three that open the app, as a tile of the small widget.
private struct OpenTile: View {
    let action: CaptureAction

    var body: some View {
        Link(destination: action.link) {
            TileFace(action: action, symbol: action.symbol, compact: true)
                .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .foregroundStyle(.primary)
    }
}

/// One of the three that open the app, as a row of the medium widget.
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
