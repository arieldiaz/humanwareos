import Foundation

/// A capture context the owner can pick, such as Life or Works. The id is sent
/// to capture intake as `context`; the colors tint the switch.
public struct CaptureContext: Sendable, Equatable, Identifiable {
    public let id: String
    public let label: String
    /// Six-digit RGB hex, without `#`, for light and dark appearance.
    public let lightHex: String
    public let darkHex: String
}

public enum ConfigurationError: Error, Equatable, Sendable {
    case missing(String)
    case invalid(String)
}

/// Everything the instance supplies at build time. Values arrive through
/// Info.plist under the `Humanware` dictionary, filled from the xcconfig files
/// in `Config/`. Hosts, not URLs, are supplied: every address is `https`.
public struct AppConfiguration: Sendable, Equatable {
    /// Public capture endpoint behind the edge credential.
    public let captureURL: URL
    /// Private domain, reachable only on the private network.
    public let privateOrigin: URL
    /// Open-thread feed on the private domain.
    public let threadsURL: URL
    /// Page the Today screen shows.
    public let todayURL: URL
    /// The dashboard feed the home screen draws, on the private domain.
    public let dashboardURL: URL
    /// The full dashboard page, opened in the browser from Settings.
    public let dashboardPageURL: URL
    /// App Group shared by the app and its extensions (queue and snapshots).
    public let appGroup: String
    /// Keychain access group shared by the app and its extensions.
    public let keychainGroup: String?
    public let contexts: [CaptureContext]
    /// Label sent to capture intake as `client`, for example `ios/1.0 (12)`.
    public let clientLabel: String

    public init(info: [String: Any]) throws {
        guard let values = info["Humanware"] as? [String: Any] else { throw ConfigurationError.missing("Humanware") }
        func text(_ key: String) throws -> String {
            guard let value = (values[key] as? String)?.trimmingCharacters(in: .whitespaces), !value.isEmpty,
                  !value.contains("$(") else { throw ConfigurationError.missing(key) }
            return value
        }
        func address(host: String, path: String) throws -> URL {
            var parts = URLComponents()
            parts.scheme = "https"
            parts.host = host
            parts.path = path.hasPrefix("/") ? path : "/" + path
            guard !host.contains("/"), let url = parts.url else { throw ConfigurationError.invalid(host) }
            return url
        }
        let privateHost = try text("PrivateHost")
        captureURL = try address(host: try text("CaptureHost"), path: (try? text("CapturePath")) ?? "/capture")
        privateOrigin = try address(host: privateHost, path: "/")
        threadsURL = try address(host: privateHost, path: (try? text("ThreadsPath")) ?? "/capture/threads")
        todayURL = try address(host: privateHost, path: (try? text("TodayPath")) ?? "/")
        let dashboard = (try? text("DashboardPath")) ?? "/dashboard/"
        dashboardPageURL = try address(host: privateHost, path: dashboard)
        dashboardURL = dashboardPageURL.appendingPathComponent("data.json")
        appGroup = try text("AppGroup")
        keychainGroup = try? text("KeychainGroup")
        contexts = try Self.contexts((try? text("Contexts")) ?? "")
        let version = info["CFBundleShortVersionString"] as? String ?? "0"
        let build = info["CFBundleVersion"] as? String ?? "0"
        clientLabel = "ios/\(version) (\(build))"
    }

    /// The running bundle's configuration. An extension carries the same keys in its own Info.plist.
    public static func current(bundle: Bundle = .main) throws -> AppConfiguration {
        try AppConfiguration(info: bundle.infoDictionary ?? [:])
    }

    /// Parses `id:Label:LIGHTHEX:DARKHEX` entries separated by spaces, for
    /// example `life:Life:287CC7:6AAFE8 works:Works:E86C2D:FF925C`. A label
    /// uses `_` for a space, because an xcconfig value cannot quote one here.
    static func contexts(_ value: String) throws -> [CaptureContext] {
        try value.split(separator: " ").map { entry in
            let fields = entry.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            let hex = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
            guard fields.count == 4,
                  fields[0].range(of: "^[a-z0-9-]{1,32}$", options: .regularExpression) != nil,
                  !fields[1].isEmpty,
                  fields[2...].allSatisfy({ $0.count == 6 && $0.unicodeScalars.allSatisfy(hex.contains) })
            else { throw ConfigurationError.invalid(String(entry)) }
            return CaptureContext(id: fields[0], label: fields[1].replacingOccurrences(of: "_", with: " "),
                                  lightHex: fields[2].uppercased(), darkHex: fields[3].uppercased())
        }
    }
}
