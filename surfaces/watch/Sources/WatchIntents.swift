import AppIntents

/// Starts recording on the Watch, for Siri, Shortcuts and the Action button
/// on models that have one. It opens the app in the foreground, which then
/// starts recording: watchOS starts a background session only from the app on
/// screen, and the intent that records without opening the app on the iPhone
/// (`AudioRecordingIntent`) requires a Live Activity, which a Watch app cannot
/// start (watchOS has no ActivityKit). The complication does the same through
/// its link.
///
/// Compiled against the watchOS SDK only; never run on a Watch.
struct RecordOnWatchIntent: AppIntent {
    static let title: LocalizedStringResource = "Record a Note"
    static let description = IntentDescription("Opens recording a voice note for your inbox.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        WatchCaptureCenter.shared.recordRequested()
        return .result()
    }
}

/// Stops the Watch's recording and saves it, then it is sent. It does not
/// open the app: it runs in the app's process, where the recording is.
///
/// Compiled against the watchOS SDK only; never run on a Watch.
struct StopOnWatchIntent: AppIntent {
    static let title: LocalizedStringResource = "Stop Recording"
    static let description = IntentDescription("Stops the voice note on this Watch and saves it, then sends it.")

    @MainActor
    func perform() async throws -> some IntentResult {
        await WatchCaptureCenter.shared.stopRequested()
        return .result()
    }
}

/// The iPhone's phrases (`CaptureShortcuts`), so the owner says the same words
/// to either device, and the Watch's earlier "Record with …". Phrases must be
/// literals for Siri to read them at build time, so they are repeated here.
struct WatchShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: RecordOnWatchIntent(),
                    phrases: ["Capture with \(.applicationName)", "New \(.applicationName) note",
                              "\(.applicationName) log", "Start \(.applicationName) log",
                              "Record with \(.applicationName)"],
                    shortTitle: "Record", systemImageName: "mic.fill")
        AppShortcut(intent: StopOnWatchIntent(),
                    phrases: ["Stop \(.applicationName) note", "Stop capture with \(.applicationName)",
                              "\(.applicationName) stop", "Stop \(.applicationName) log", "End \(.applicationName) log"],
                    shortTitle: "Stop", systemImageName: "stop.fill")
    }
}
