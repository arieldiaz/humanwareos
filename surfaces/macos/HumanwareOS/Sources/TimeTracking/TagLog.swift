import Foundation

/// One row of the `context` table: something the owner said they were doing.
/// `end` is nil while the tag runs.
public struct ContextTag: Equatable {
    public var id: Int64
    public var start: Date
    public var end: Date?
    public var device: String
    public var category: String
    public var detail: String?
    public var note: String?
    /// `menu` for a tag started from the menu (including when the hotkey opened it), `range` for one added after the fact.
    public var source: String

    public init(id: Int64 = 0, start: Date, end: Date? = nil, device: String, category: String,
                detail: String? = nil, note: String? = nil, source: String) {
        self.id = id
        self.start = start
        self.end = end
        self.device = device
        self.category = category
        self.detail = detail
        self.note = note
        self.source = source
    }

    public var choice: TagChoice { TagChoice(category: category, detail: detail) }
    public var name: String { choice.name }

    /// Elapsed time as hours and minutes, `0:42`, `1:05`. Minutes round down, so it never runs ahead of the clock.
    public func elapsedText(at now: Date) -> String {
        let minutes = max(0, Int(now.timeIntervalSince(start) / 60))
        return "\(minutes / 60):" + String(format: "%02d", minutes % 60)
    }

    /// The menu's status line while this tag runs: `Cooking · 0:42`.
    public func statusLine(at now: Date) -> String { "\(name) · \(elapsedText(at: now))" }
}

/// A tag change the rules refuse. `description` is written for the owner to read in a panel.
public struct TagError: Error, CustomStringConvertible {
    public let description: String
}

/// The rules of the declared layer, over the `context` table.
///
/// - At most one tag runs per device; starting one ends the running one at that instant.
/// - A running tag is only ever ended by the owner: `stop()` now, or `stop(at:)` for a
///   forgotten stop. Nothing here, and nothing the activity tracker does, ends one on
///   lock, sleep, quit or relaunch, because the activities worth tagging are often the
///   ones spent away from the screen.
/// - A range is inserted closed and touches no other row, so it may overlap the running
///   tag and other ranges: the owner sometimes did two things at once.
///
/// The clock is injected, so tests never wait. Used from one thread.
public final class TagLog {
    /// The longest range that can be added after the fact; a longer one is almost surely a typo.
    public static let maxRange: TimeInterval = 24 * 3600
    /// How many distinct recent tags the menu offers.
    public static let recentCount = 5

    private let store: ActivityStore
    private let device: String
    private let clock: () -> Date

    public init(store: ActivityStore, device: String, clock: @escaping () -> Date = Date.init) {
        self.store = store
        self.device = device
        self.clock = clock
    }

    /// The tag running on this device, if any.
    public func running() throws -> ContextTag? {
        try store.runningContext(device: device)
    }

    /// Starts `choice` now, ending the running tag at the same instant.
    @discardableResult
    public func start(_ choice: TagChoice, note: String? = nil) throws -> ContextTag {
        let now = clock()
        return try store.inTransaction {
            if let open = try store.runningContext(device: device) {
                try store.updateContextEnd(id: open.id, to: max(now, open.start))
            }
            return try store.insert(ContextTag(start: now, device: device, category: choice.category,
                                               detail: Self.clean(choice.detail), note: Self.clean(note), source: "menu"))
        }
    }

    /// Ends the running tag now.
    @discardableResult
    public func stop() throws -> ContextTag {
        try stop(at: clock(), allowingNow: true)
    }

    /// Ends the running tag at an earlier time, to correct a forgotten stop. The time must be
    /// after the tag started and not in the future.
    @discardableResult
    public func stop(at end: Date) throws -> ContextTag {
        try stop(at: end, allowingNow: false)
    }

    private func stop(at end: Date, allowingNow: Bool) throws -> ContextTag {
        guard var open = try store.runningContext(device: device) else { throw TagError(description: "No tag is running.") }
        if end > clock() { throw TagError(description: "The stop time can't be in the future.") }
        // Stopping now is always allowed, even within the start's own second.
        if end <= open.start && !(allowingNow && end == open.start) {
            throw TagError(description: "The stop time must be after the tag started (\(Self.shortTime(open.start))).")
        }
        try store.updateContextEnd(id: open.id, to: end)
        open.end = end
        return open
    }

    /// Adds a finished range with source `range`. The end must be after the start, not in the
    /// future, and at most 24 hours later. No other row changes.
    @discardableResult
    public func addRange(_ choice: TagChoice, from start: Date, to end: Date, note: String? = nil) throws -> ContextTag {
        if end <= start { throw TagError(description: "The end must be after the start.") }
        if end > clock() { throw TagError(description: "The end can't be in the future.") }
        if end.timeIntervalSince(start) > Self.maxRange { throw TagError(description: "A range can't be longer than 24 hours.") }
        return try store.insert(ContextTag(start: start, end: end, device: device, category: choice.category,
                                           detail: Self.clean(choice.detail), note: Self.clean(note), source: "range"))
    }

    /// The last distinct tags used, newest first, from the table.
    public func recent() throws -> [TagChoice] {
        try store.recentTags(limit: Self.recentCount)
    }

    /// An empty or blank value is stored as NULL.
    static func clean(_ text: String?) -> String? {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty ?? true) ? nil : trimmed
    }

    private static func shortTime(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }
}
