import AppKit
import TimeTracking

/// The manual tag layer on the Mac: starts, stops and back-fills tags, and tells the
/// menu what to show. The rules live in `TagLog`; this class opens the store, reads
/// the categories file and runs the two small panels.
///
/// Independent of the automatic activity tracker: tags work whether it is on or off,
/// and nothing here ends a running tag except the owner.
final class TagController {
    /// Called when the running tag or its elapsed minute changes, so the menu bar can redraw.
    var onChange: (() -> Void)?

    private var log: TagLog?
    private var timer: Timer?

    init() {
        refresh()
    }

    // MARK: State for the menu

    /// The categories file, read now so an edit shows on the next menu open.
    var categories: [TagCategory] {
        let loaded = TagCatalog.load(from: TimeTrackingLocation.categoriesURL(in: TimeTrackingLocation.directory))
        if let problem = loaded.problem { NSLog("HumanwareOS tag categories: \(problem)") }
        return loaded.categories
    }

    var running: ContextTag? { attempt("read the running tag") { try $0.running() } ?? nil }
    var recent: [TagChoice] { attempt("read recent tags") { try $0.recent() } ?? [] }

    /// What sits beside the butterfly: `Cooking 0:42`, or nothing when no tag runs.
    var statusTitle: String? {
        guard let tag = running else { return nil }
        let name = tag.name.count > 20 ? String(tag.name.prefix(19)) + "…" : tag.name
        return "\(name) \(tag.elapsedText(at: Date()))"
    }

    // MARK: Actions

    func start(_ choice: TagChoice) {
        attempt("start a tag", alert: true) { try $0.start(choice) }
        refresh()
    }

    func stop() {
        attempt("stop the tag", alert: true) { try $0.stop() }
        refresh()
    }

    /// Asks when the running tag really ended, defaulting to now; the reason is shown and the value kept when it is refused.
    func stopAt() {
        guard let tag = running else { return }
        let picker = Self.datePicker(Date())
        let alert = NSAlert()
        alert.messageText = "Stop \(tag.name) at…"
        alert.informativeText = "It started at \(Self.formatted(tag.start))."
        alert.accessoryView = Self.form([("Stopped", picker)])
        alert.addButton(withTitle: "Stop")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        while alert.runModal() == .alertFirstButtonReturn {
            do {
                try openLog().stop(at: picker.dateValue)
                break
            } catch {
                alert.informativeText = "\(error) Change the time and try again."
            }
        }
        refresh()
    }

    /// One panel: which tag, from when to when, and an optional note. A refused range shows the reason and keeps what was typed.
    func addRange() {
        let choices = categories.flatMap(\.choices)
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.addItems(withTitles: choices.map(\.label))
        if let last = recent.first, let index = choices.firstIndex(of: last) { popup.selectItem(at: index) }
        let end = Self.roundedDownToMinute(Date())
        let start = Self.datePicker(end.addingTimeInterval(-3600))
        let finish = Self.datePicker(end)
        let note = NSTextField(string: "")
        note.placeholderString = "Optional"
        note.widthAnchor.constraint(equalToConstant: 220).isActive = true

        let alert = NSAlert()
        alert.messageText = "Add a Range"
        alert.informativeText = "A finished stretch of time, up to 24 hours."
        alert.accessoryView = Self.form([("Tag", popup), ("From", start), ("To", finish), ("Note", note)])
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        while alert.runModal() == .alertFirstButtonReturn {
            do {
                try openLog().addRange(choices[popup.indexOfSelectedItem], from: start.dateValue, to: finish.dateValue, note: note.stringValue)
                break
            } catch {
                alert.informativeText = "\(error) Change it and try again."
            }
        }
        refresh()
    }

    // MARK: Menu bar refresh

    /// Redraws the menu bar and schedules the next redraw for the instant the elapsed minute turns over.
    func refresh() {
        timer?.invalidate()
        timer = nil
        onChange?()
        guard let tag = running else { return }
        let elapsed = Date().timeIntervalSince(tag.start)
        let next = tag.start.addingTimeInterval((elapsed / 60).rounded(.down) * 60 + 60)
        // Common modes keep the title current while a menu is open or a panel is up.
        let timer = Timer(fire: next, interval: 0, repeats: false) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    // MARK: Plumbing

    private func openLog() throws -> TagLog {
        if let log { return log }
        let store = try ActivityStore(directory: TimeTrackingLocation.directory)
        let opened = TagLog(store: store, device: TimeTrackingController.deviceName)
        log = opened
        return opened
    }

    /// Runs `body` on the log; a failure is logged, and shown when the owner just asked for the action.
    @discardableResult
    private func attempt<T>(_ what: String, alert showAlert: Bool = false, _ body: (TagLog) throws -> T) -> T? {
        do {
            return try body(openLog())
        } catch {
            NSLog("HumanwareOS tags: could not \(what): \(error)")
            if showAlert {
                let alert = NSAlert()
                alert.messageText = "Could not \(what)"
                alert.informativeText = "\(error)"
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            }
            return nil
        }
    }

    private static func datePicker(_ date: Date) -> NSDatePicker {
        let picker = NSDatePicker()
        picker.datePickerStyle = .textFieldAndStepper
        picker.datePickerElements = [.yearMonthDay, .hourMinute]
        picker.dateValue = date
        return picker
    }

    /// Labelled rows for a panel's accessory view.
    private static func form(_ rows: [(String, NSView)]) -> NSView {
        let grid = NSGridView(views: rows.map { [NSTextField(labelWithString: $0.0), $0.1] })
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 8
        grid.columnSpacing = 8
        grid.frame.size = grid.fittingSize
        return grid
    }

    private static func roundedDownToMinute(_ date: Date) -> Date {
        Date(timeIntervalSinceReferenceDate: (date.timeIntervalSinceReferenceDate / 60).rounded(.down) * 60)
    }

    private static func formatted(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        return f.string(from: date)
    }
}
