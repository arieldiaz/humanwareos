import Foundation

/// Turns a stream of readings into spans in the store.
///
/// A reading equal to the open span extends it (the store gets the new end at every
/// sample, so a crash costs at most one sample). A different one closes the open span
/// at the new sample's time, so spans touch rather than leave a sample-sized hole, and
/// opens the next. Two exceptions keep the record honest:
///
/// - A gap of more than three sample intervals since the open span's last sample
///   (the app was stopped, the Mac was busy) is never stretched over: the old span
///   keeps its last end and a new span starts.
/// - Idle begins at the last input, not when it is noticed: the idle span starts
///   `idleSeconds` before the sample that found it, and the active span before it is
///   trimmed to match.
///
/// A span that ends `asleep` ends at the next sample, since the wake-up is what
/// reveals it. The clock and the source are injected, so tests never wait.
public final class ActivityTracker {
    /// The text recorded in place of a window title for an excluded application.
    public static let excludedTitle = "excluded"

    private let store: ActivityStore
    private let settings: TrackerSettings
    private let device: String
    private let clock: () -> Date
    private let source: ActivitySource
    private let excluded: Set<String>

    /// The span the next equal sample would extend, if any.
    public private(set) var current: ActivitySpan?
    public var onError: ((Error) -> Void)?

    public init(store: ActivityStore, settings: TrackerSettings, device: String,
                source: ActivitySource, clock: @escaping () -> Date = Date.init) {
        self.store = store
        self.settings = settings
        self.device = device
        self.source = source
        self.clock = clock
        self.excluded = Set(settings.excludeBundleIds)
    }

    /// Takes one sample now. A failed write is reported to `onError` and retried by the next sample.
    public func tick() {
        do {
            try record(source.read(excluding: excluded), at: clock())
        } catch {
            onError?(error)
        }
    }

    /// Forgets the open span, so a resumed tracker starts a new one rather than stretching the old.
    public func stop() { current = nil }

    public func record(_ reading: ActivityReading, at now: Date) throws {
        let state: ActivityState = reading.isAsleep ? .asleep
            : reading.isLocked ? .locked
            : reading.idleSeconds >= settings.idleSeconds ? .idle : .active
        // Behind a lock screen or asleep, nothing is in front, so no title is kept.
        var title: String? = (state == .active || state == .idle) ? reading.windowTitle : nil
        if state == .active || state == .idle, let id = reading.bundleId, excluded.contains(id) {
            title = Self.excludedTitle
        }
        var next = ActivitySpan(start: now, end: now, device: device, state: state,
                                bundleId: reading.bundleId, appName: reading.appName, windowTitle: title)

        guard var open = current else {
            current = try store.insert(next)
            return
        }

        let gap = now.timeIntervalSince(open.end) > 3 * settings.sampleSeconds
        if !gap && open.sameKind(as: next) {
            open.end = now
            try store.updateEnd(id: open.id, to: now)
            current = open
            return
        }

        if state == .idle && open.state == .active && !gap {
            next.start = max(now.addingTimeInterval(-reading.idleSeconds), open.start)
            if next.start == open.start {
                // The whole open span turned out to be idle: it never really was active.
                try store.delete(id: open.id)
            } else {
                try store.updateEnd(id: open.id, to: next.start)
            }
        } else {
            try store.updateEnd(id: open.id, to: (gap && open.state != .asleep) ? open.end : now)
        }
        current = try store.insert(next)
    }
}
