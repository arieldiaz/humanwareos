#if os(iOS)
import AppIntents

/// Offers the capture intents to the Action button, Spotlight and Siri. Every
/// phrase uses the app's name token, which is the only way App Shortcuts name
/// the app, so the phrases follow the instance's `HW_APP_NAME`. The app declares
/// no alternative names: Apple recognizes them only for apps with an Intents
/// extension. App target only: an app has one
/// shortcuts provider, so the widget extension does not compile this file.
public struct CaptureShortcuts: AppShortcutsProvider {
    public static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartCaptureIntent(),
                    phrases: ["Capture with \(.applicationName)", "New \(.applicationName) note",
                              "\(.applicationName) log", "Start \(.applicationName) log"],
                    shortTitle: "Capture", systemImageName: "mic.fill")
        AppShortcut(intent: StopCaptureIntent(),
                    phrases: ["Stop \(.applicationName) note", "Stop capture with \(.applicationName)",
                              "\(.applicationName) stop", "Stop \(.applicationName) log", "End \(.applicationName) log"],
                    shortTitle: "Stop Capture", systemImageName: "stop.fill")
        // One shortcut for each action: "Log Meal with …", "Quick Note with …".
        AppShortcut(intent: OpenCaptureIntent(),
                    phrases: ["\(\.$target) with \(.applicationName)"],
                    shortTitle: "Open Capture", systemImageName: "camera")
    }
}
#endif
