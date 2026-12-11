import AppKit
import ApplicationServices
import TimeTracking
import UniformTypeIdentifiers

/// Runs the automatic activity tracker and offers what the menu needs: start and
/// pause, the Accessibility permission, CSV export (activity and tags) and the data folder.
///
/// Tracking is off until the owner starts it, and the choice survives a relaunch.
/// Everything stays on this Mac; the only way data leaves is the export the owner saves.
final class TimeTrackingController {
    private static let enabledKey = "timeTrackingEnabled"
    private static let askedKey = "timeTrackingAskedAccessibility"
    /// The most recent days an export covers.
    private static let exportDays = 30

    private let defaults = UserDefaults.standard
    private var timer: Timer?
    private var sampler: ActivitySampler?
    private var tracker: ActivityTracker?

    /// Resumes tracking at launch when the owner left it on.
    init() {
        if isEnabled { startTracking() }
    }

    var isEnabled: Bool { defaults.bool(forKey: Self.enabledKey) }
    /// False until the owner has started tracking once, so the menu can say "Off" before and "Paused" after.
    var hasEverRun: Bool { defaults.object(forKey: Self.enabledKey) != nil }
    var hasAccessibilityAccess: Bool { ActivitySampler.hasAccessibilityAccess }
    var currentAppName: String? { tracker?.current?.appName }

    // MARK: Start and pause

    func toggle() {
        if isEnabled {
            defaults.set(false, forKey: Self.enabledKey)
            stopTracking()
        } else {
            defaults.set(true, forKey: Self.enabledKey)
            // Asked once, at the first start; after that the menu offers it while titles are missing.
            if !hasAccessibilityAccess, !defaults.bool(forKey: Self.askedKey) {
                defaults.set(true, forKey: Self.askedKey)
                requestAccessibilityAccess()
            }
            startTracking()
        }
    }

    private func startTracking() {
        stopTracking()
        let directory = TimeTrackingLocation.directory
        let loaded = TrackerSettings.load(from: TimeTrackingLocation.settingsURL(in: directory))
        if let problem = loaded.problem { NSLog("HumanwareOS time tracking settings: \(problem)") }
        do {
            let store = try ActivityStore(directory: directory)
            let sampler = ActivitySampler()
            let tracker = ActivityTracker(store: store, settings: loaded.settings,
                                          device: Self.deviceName, source: sampler)
            tracker.onError = { NSLog("HumanwareOS time tracking write failed: \($0)") }
            sampler.onStateChange = { [weak tracker] in tracker?.tick() }
            self.sampler = sampler
            self.tracker = tracker
            // Common modes keep sampling while a menu is open or a save panel is up.
            let timer = Timer(timeInterval: loaded.settings.sampleSeconds, repeats: true) { [weak tracker] _ in tracker?.tick() }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
            tracker.tick()
        } catch {
            NSLog("HumanwareOS time tracking could not open its data: \(error)")
        }
    }

    private func stopTracking() {
        timer?.invalidate()
        timer = nil
        tracker?.stop()
        tracker = nil
        sampler = nil
    }

    static var deviceName: String { Host.current().localizedName ?? ProcessInfo.processInfo.hostName }

    // MARK: Accessibility

    /// Shows the system prompt and opens the Accessibility pane, where the owner turns the switch on.
    func requestAccessibilityAccess() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        if let pane = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(pane)
        }
    }

    // MARK: Export and folder

    /// Saves the `activity` table for the last 30 days as CSV, to a place the owner picks.
    func exportCSV() {
        export(name: "activity", noun: "activity") { try $0.exportActivityCSV(from: $1, to: $2) }
    }

    /// Saves the `context` table (manual tags) for the last 30 days as CSV.
    func exportTagsCSV() {
        export(name: "tags", noun: "tags") { try $0.exportContextCSV(from: $1, to: $2) }
    }

    private func export(name: String, noun: String, csv: (ActivityStore, Date, Date) throws -> String) {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let from = calendar.date(byAdding: .day, value: -(Self.exportDays - 1), to: today) ?? today
        let to = calendar.date(byAdding: .day, value: 1, to: today) ?? today.addingTimeInterval(86_400)

        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.dateFormat = "yyyy-MM-dd"

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "\(name)-\(day.string(from: from))-to-\(day.string(from: today)).csv"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let store = try ActivityStore(directory: TimeTrackingLocation.directory)
            try csv(store, from, to).write(to: url, atomically: true, encoding: .utf8)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could not export \(noun)"
            alert.informativeText = "\(error)"
            alert.runModal()
        }
    }

    /// Opens the data folder in Finder, creating it first so the menu item always works.
    func showData() {
        let directory = TimeTrackingLocation.directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(directory)
    }
}
