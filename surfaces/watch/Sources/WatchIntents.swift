import AppIntents

/// Starts recording on the Watch, for Siri, Shortcuts and the Action button
/// on models that have one. It opens the app in the foreground: watchOS
/// starts the microphone's background session only from the app on screen,
/// so this cannot record with the app closed. The complication does the same
/// through its link.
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

struct WatchShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: RecordOnWatchIntent(),
                    phrases: ["Record with \(.applicationName)", "New \(.applicationName) note"],
                    shortTitle: "Record", systemImageName: "mic.fill")
    }
}
