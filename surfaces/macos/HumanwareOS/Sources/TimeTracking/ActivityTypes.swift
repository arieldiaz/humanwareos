import Foundation

/// What the Mac was doing for one span. `locked` and `asleep` outrank `idle`,
/// which outranks `active`.
public enum ActivityState: String, Equatable {
    case active, idle, locked, asleep
}

/// What the sampler saw at one instant, before any rule is applied. The sampler
/// (AppKit) fills it in; the tracker (no AppKit) decides what it means.
public struct ActivityReading: Equatable {
    public var bundleId: String?
    public var appName: String?
    /// The focused window's title; nil when the Accessibility permission is missing or the app has no window.
    public var windowTitle: String?
    /// Seconds since the last keyboard or pointer input.
    public var idleSeconds: Double
    public var isLocked: Bool
    public var isAsleep: Bool

    public init(bundleId: String? = nil, appName: String? = nil, windowTitle: String? = nil,
                idleSeconds: Double = 0, isLocked: Bool = false, isAsleep: Bool = false) {
        self.bundleId = bundleId
        self.appName = appName
        self.windowTitle = windowTitle
        self.idleSeconds = idleSeconds
        self.isLocked = isLocked
        self.isAsleep = isAsleep
    }
}

/// Where readings come from. Injected so tests never touch the real Mac.
public protocol ActivitySource {
    /// `excluding` names applications whose window title must not be read at all,
    /// so an excluded title never even reaches memory.
    func read(excluding: Set<String>) -> ActivityReading
}

/// One row of the `activity` table. `url` and `domain` exist in the schema for the
/// browser milestone and are not written yet.
public struct ActivitySpan: Equatable {
    public var id: Int64
    public var start: Date
    public var end: Date
    public var device: String
    public var state: ActivityState
    public var bundleId: String?
    public var appName: String?
    public var windowTitle: String?

    public init(id: Int64 = 0, start: Date, end: Date, device: String, state: ActivityState,
                bundleId: String? = nil, appName: String? = nil, windowTitle: String? = nil) {
        self.id = id
        self.start = start
        self.end = end
        self.device = device
        self.state = state
        self.bundleId = bundleId
        self.appName = appName
        self.windowTitle = windowTitle
    }

    /// Two readings that are equal in this sense belong to the same span.
    func sameKind(as other: ActivitySpan) -> Bool {
        state == other.state && bundleId == other.bundleId && appName == other.appName && windowTitle == other.windowTitle
    }
}
