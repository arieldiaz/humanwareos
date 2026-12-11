import Foundation

/// Where the tracker keeps its files, one folder per Mac.
public enum TimeTrackingLocation {
    public static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/HumanwareOS/TimeTracking", isDirectory: true)
    }
    public static let databaseName = "timetracking.sqlite3"
    public static let settingsName = "settings.json"
    public static let categoriesName = "categories.json"

    public static func databaseURL(in directory: URL) -> URL { directory.appendingPathComponent(databaseName) }
    public static func settingsURL(in directory: URL) -> URL { directory.appendingPathComponent(settingsName) }
    public static func categoriesURL(in directory: URL) -> URL { directory.appendingPathComponent(categoriesName) }
}

/// The owner-editable settings. The file is written once, with these defaults,
/// when it is missing; after that the tracker only reads it, so edits and keys it
/// does not know about are never overwritten or dropped. Changes apply the next
/// time tracking starts.
public struct TrackerSettings: Equatable {
    /// No input for this long makes a span `idle`.
    public var idleSeconds: Double = 180
    /// The sampling interval; a gap of more than three of these starts a new span.
    public var sampleSeconds: Double = 5
    /// Applications by bundle identifier whose window titles are recorded as `excluded`.
    public var excludeBundleIds: [String] = TrackerSettings.defaultExcludeBundleIds

    public static let defaultExcludeBundleIds = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.apple.keychainaccess",
        "com.apple.Passwords",
        "com.bitwarden.desktop",
        "com.lastpass.LastPass",
        "com.dashlane.dashlanephonefinal",
    ]

    public init() {}

    /// Reads `settings.json`, creating it with the defaults when missing. A file that
    /// is present is never rewritten: a missing key falls back to its default and an
    /// unreadable file yields the defaults plus a `problem` to log.
    public static func load(from url: URL) -> (settings: TrackerSettings, problem: String?) {
        let fm = FileManager.default
        var settings = TrackerSettings()
        guard fm.fileExists(atPath: url.path) else {
            do {
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try settings.defaultFileContents().write(to: url, options: .withoutOverwriting)
                return (settings, nil)
            } catch {
                return (settings, "could not create \(url.path): \(error.localizedDescription)")
            }
        }
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (settings, "\(url.path) is not a JSON object; using defaults")
        }
        if let value = (object["idleSeconds"] as? NSNumber)?.doubleValue, value > 0 { settings.idleSeconds = value }
        if let value = (object["sampleSeconds"] as? NSNumber)?.doubleValue, value > 0 { settings.sampleSeconds = value }
        if let list = object["excludeBundleIds"] as? [String] { settings.excludeBundleIds = list }
        return (settings, nil)
    }

    private func defaultFileContents() throws -> Data {
        let object: [String: Any] = [
            "idleSeconds": Int(idleSeconds),
            "sampleSeconds": Int(sampleSeconds),
            "excludeBundleIds": excludeBundleIds,
        ]
        var data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        data.append(0x0A)
        return data
    }
}
