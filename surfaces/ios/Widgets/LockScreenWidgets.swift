// Builds only in the Xcode project (see README.md), not in the Swift package.
import AppIntents
import SwiftUI
import WidgetKit

/// The four captures as Lock Screen widgets: one circle each, so the row under
/// the clock holds whichever of them are added, up to all four. Each does what
/// its tile of the Home Screen widget does. Voice Note is a button that runs
/// the recording intent, so recording starts without opening the app; the
/// other three open the app on the camera, the camera for a meal, or the note
/// field. They show nothing that changes, so they share the Home Screen
/// widget's one-entry timeline.
///
/// Compiled for the iPhone simulator and iPhoneOS SDKs, never run on a device.
struct VoiceLockWidget: Widget {
    var body: some WidgetConfiguration { lockWidget(.voice, "Record a voice note without opening the app.") }
}

struct PhotoLockWidget: Widget {
    var body: some WidgetConfiguration { lockWidget(.photo, "Take a photo to send to your inbox.") }
}

struct MealLockWidget: Widget {
    var body: some WidgetConfiguration { lockWidget(.meal, "Photograph a meal for your meal log.") }
}

struct NoteLockWidget: Widget {
    var body: some WidgetConfiguration { lockWidget(.note, "Type a note for your inbox.") }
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
            Button(intent: StartCaptureIntent()) { face }
                .buttonStyle(.plain)
                .accessibilityHint("Starts recording without opening the app")
                // Where a tap does not reach the button, it opens the app
                // recording, as the Voice Note quick action does.
                .widgetURL(action.link)
        } else {
            face.widgetURL(action.link)
        }
    }

    private var face: some View {
        ZStack {
            AccessoryWidgetBackground()
            Image(systemName: action == .voice ? "mic.fill" : action.symbol)
                .font(.system(size: 24, weight: .semibold))
                .widgetAccentable()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(action.title)
    }
}
