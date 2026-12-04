#if os(iOS)
import AppIntents

/// Offers the recording intents to the Action button, Spotlight and Siri. App
/// target only: an app has one shortcuts provider, so the widget extension
/// does not compile this file.
public struct CaptureShortcuts: AppShortcutsProvider {
    public static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartCaptureIntent(),
                    phrases: ["Capture with \(.applicationName)", "New \(.applicationName) note"],
                    shortTitle: "Capture", systemImageName: "mic.fill")
        AppShortcut(intent: StopCaptureIntent(),
                    phrases: ["Stop \(.applicationName) note", "Stop capture with \(.applicationName)"],
                    shortTitle: "Stop Capture", systemImageName: "stop.fill")
    }
}
#endif
