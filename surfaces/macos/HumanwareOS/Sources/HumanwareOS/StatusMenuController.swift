import AppKit
import TimeTracking

/// Owns the menu-bar status item and its real `NSMenu`. Everything the app shows
/// is a stock AppKit primitive — standard `NSMenuItem`s, `NSMenuItem.separator()`
/// dividers, SF Symbol images, section headers, the standard disabled state — so
/// the OS restyles the whole surface with each macOS release and we never hand-
/// match another app's pixels. The one sanctioned custom view is the capture
/// field at the top (a text field cannot be a plain menu item).
///
/// Capture path: `⏎` in the field sends a note to capture intake (`onSubmitNote`)
/// and closes the menu. `⌥Space` opens the menu; whether the
/// in-menu field can take keystrokes during menu tracking is decided empirically
/// (see `focusDiagnostics`) — if it cannot, `AppDelegate` routes `⌥Space` to the
/// minimal borderless field instead, per the build brief's sanctioned fallback.
final class StatusMenuController: NSObject, NSMenuDelegate, NSTextFieldDelegate {
    /// Native menus size themselves from their longest title and offer no maximum width. Keep every dynamic label bounded so an operational error or thread title cannot stretch the menu across the screen.
    private static let menuTitleLimit = 36
    private let statusItem: NSStatusItem
    private let captureField: NSTextField
    private let captureItemView: NSView

    private var threadSnapshot: ThreadSnapshot?
    private var threadError: String?
    private let timeTracking = TimeTrackingController()
    private let tags = TagController()

    /// When true, the capture field is embedded as the top custom-view menu item
    /// and ⌥Space focuses it. Default false: AppKit does not reliably route key
    /// events to a menu item's view during tracking, so capture uses the
    /// borderless field instead and the menu shows a discoverable "Capture note…"
    /// item. Flip on only if a keystroke test confirms in-menu typing works.
    var includeCaptureFieldInMenu = false

    /// Invoked when the standard "Capture note…" menu item is chosen (borderless
    /// field mode). Set by `AppDelegate` to present the capture field.
    var onCaptureRequested: (() -> Void)?
    /// A note typed in the in-menu field.
    var onSubmitNote: ((String) -> Void)?
    /// Record Audio Note starts a recording, or stops the one running.
    var onRecordAudioNote: (() -> Void)?
    var isRecordingAudioNote: () -> Bool = { false }
    var onOpenSettings: (() -> Void)?
    var onCheckForUpdates: (() -> Void)?

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        // Capture field: a plain stock text field, no custom colors/fonts. The
        // rounded bezel is the standard AppKit search/entry look; the OS owns it.
        let field = NSTextField()
        field.placeholderString = "Capture anything…"
        field.bezelStyle = .roundedBezel
        field.isBezeled = true
        field.focusRingType = .default
        field.translatesAutoresizingMaskIntoConstraints = false
        captureField = field

        // Menu-width host for the field with the standard menu-item side inset.
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 30))
        host.addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 14),
            field.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -14),
            field.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            host.heightAnchor.constraint(equalToConstant: 30),
            host.widthAnchor.constraint(greaterThanOrEqualToConstant: 240),
        ])
        captureItemView = host

        super.init()

        field.delegate = self
        field.target = self
        field.action = #selector(captureSubmitted)

        if let button = statusItem.button {
            button.image = ButterflyIcon.image(pointSize: 19)
            button.toolTip = "HumanwareOS — capture (⌥Space), tags (⌃⌥T)"
        }
        statusItem.menu = buildMenu()
        tags.onChange = { [weak self] in self?.updateStatusTitle() }
        updateStatusTitle()

        refreshThreads()
    }

    var statusButton: NSStatusBarButton? { statusItem.button }

    // MARK: Menu construction

    /// Builds the whole menu from stock primitives. Rebuilt on each open via
    /// `menuNeedsUpdate` so thread lines reflect the newest snapshot.
    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        populate(menu)
        return menu
    }

    private func populate(_ menu: NSMenu) {
        menu.removeAllItems()

        if includeCaptureFieldInMenu {
            // The one sanctioned custom-view item.
            let captureItem = NSMenuItem()
            captureItem.view = captureItemView
            menu.addItem(captureItem)
        } else {
            // Discoverable standard capture command → opens the borderless field.
            // The ⌥Space shortcut is shown the stock way (right-aligned key
            // equivalent); the global hotkey is what actually fires it.
            let capture = NSMenuItem(title: "Capture note…", action: #selector(captureRequested), keyEquivalent: " ")
            capture.keyEquivalentModifierMask = .option
            capture.image = NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: "Capture")
            capture.target = self
            menu.addItem(capture)
        }
        let recording = isRecordingAudioNote()
        let record = NSMenuItem(title: recording ? "Stop Audio Note" : "Record Audio Note…",
                                action: #selector(recordAudioNote), keyEquivalent: "")
        record.image = NSImage(systemSymbolName: recording ? "stop.circle" : "mic", accessibilityDescription: record.title)
        record.target = self
        menu.addItem(record)

        // Do not expose roadmap capture modes as disabled commands. Disabled
        // controls mean "temporarily unavailable"; these features do not exist
        // yet, so showing them here makes the current product look broken.

        menu.addItem(.separator())
        addSectionHeader(menu, threadHeader)
        populateThreads(menu)
        let allThreads = NSMenuItem(title: "Open all threads…", action: #selector(openThreads), keyEquivalent: "")
        allThreads.target = self
        menu.addItem(allThreads)

        menu.addItem(.separator())
        populateTags(menu)

        menu.addItem(.separator())
        populateTimeTracking(menu)

        // Footer.
        menu.addItem(.separator())
        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        let open = NSMenuItem(title: "Open HumanwareOS ↗", action: #selector(openDashboard), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        let updates = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        updates.target = self
        menu.addItem(updates)
        let quit = NSMenuItem(title: "Quit HumanwareOS", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    /// The Tags section: what the owner said they are doing, and the ways to change it.
    /// Independent of the automatic activity tracker below it.
    private func populateTags(_ menu: NSMenu) {
        addSectionHeader(menu, "Tags")
        let running = tags.running
        if let running {
            addInfo(menu, running.statusLine(at: Date()))
            let stop = NSMenuItem(title: "Stop \(truncated(running.name, limit: Self.menuTitleLimit))", action: #selector(stopTag), keyEquivalent: "")
            stop.target = self
            menu.addItem(stop)
            let stopAt = NSMenuItem(title: "Stop at…", action: #selector(stopTagAt), keyEquivalent: "")
            stopAt.target = self
            menu.addItem(stopAt)
        } else {
            addInfo(menu, "No tag running")
        }

        let start = NSMenuItem(title: "Start Tag", action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: "Start Tag")
        submenu.autoenablesItems = false
        let recent = tags.recent
        for choice in recent { submenu.addItem(startItem(choice, title: choice.label)) }
        if !recent.isEmpty { submenu.addItem(.separator()) }
        for category in tags.categories {
            if category.details.isEmpty {
                submenu.addItem(startItem(TagChoice(category: category.category), title: category.category))
            } else {
                let item = NSMenuItem(title: category.category, action: nil, keyEquivalent: "")
                let details = NSMenu(title: category.category)
                details.autoenablesItems = false
                for choice in category.choices { details.addItem(startItem(choice, title: choice.name)) }
                item.submenu = details
                submenu.addItem(item)
            }
        }
        start.submenu = submenu
        menu.addItem(start)

        let range = NSMenuItem(title: "Add a Range…", action: #selector(addTagRange), keyEquivalent: "")
        range.target = self
        menu.addItem(range)
        let export = NSMenuItem(title: "Export Tags as CSV…", action: #selector(exportTags), keyEquivalent: "")
        export.target = self
        menu.addItem(export)
    }

    private func startItem(_ choice: TagChoice, title: String) -> NSMenuItem {
        let item = NSMenuItem(title: truncated(title, limit: Self.menuTitleLimit), action: #selector(startTag(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = choice
        return item
    }

    /// The running tag and its elapsed time beside the butterfly; just the butterfly when none runs.
    private func updateStatusTitle() {
        guard let button = statusItem.button else { return }
        if let title = tags.statusTitle {
            button.title = " " + title
            button.imagePosition = .imageLeft
        } else {
            button.title = ""
            button.imagePosition = .imageOnly
        }
    }

    /// The Automatic Activity section: what the tracker is doing, one start/pause item, the
    /// permission shortcut only while it is needed, and the owner's two ways to the data.
    private func populateTimeTracking(_ menu: NSMenu) {
        addSectionHeader(menu, "Automatic Activity")
        let missingAccess = timeTracking.isEnabled && !timeTracking.hasAccessibilityAccess
        if !timeTracking.isEnabled {
            addInfo(menu, timeTracking.hasEverRun ? "Paused" : "Off")
        } else if missingAccess {
            addInfo(menu, "Window titles need Accessibility access")
        } else if let app = timeTracking.currentAppName {
            addInfo(menu, "Tracking · \(app)")
        } else {
            addInfo(menu, "Tracking")
        }

        let toggle = NSMenuItem(
            title: timeTracking.isEnabled ? "Pause Time Tracking" : "Start Time Tracking",
            action: #selector(toggleTimeTracking), keyEquivalent: ""
        )
        toggle.target = self
        menu.addItem(toggle)
        if missingAccess {
            let grant = NSMenuItem(title: "Grant Accessibility Access…", action: #selector(grantAccessibility), keyEquivalent: "")
            grant.target = self
            menu.addItem(grant)
        }
        let export = NSMenuItem(title: "Export Activity as CSV…", action: #selector(exportActivity), keyEquivalent: "")
        export.target = self
        menu.addItem(export)
        let show = NSMenuItem(title: "Show Time Tracking Data", action: #selector(showTimeTrackingData), keyEquivalent: "")
        show.target = self
        menu.addItem(show)
    }

    private func populateThreads(_ menu: NSMenu) {
        if let snapshot = threadSnapshot, snapshot.ok {
            if snapshot.groups.isEmpty {
                addInfo(menu, "No active threads")
                return
            }
            for group in snapshot.groups {
                let label = group.label
                let statusItem = NSMenuItem(
                    title: "\(label): \(group.threads.count)",
                    action: nil,
                    keyEquivalent: ""
                )
                statusItem.image = statusImage(group.status, label: label)
                let submenu = NSMenu(title: label)
                for channel in group.channels {
                    addSectionHeader(submenu, "#\(channel.channel)")
                    for thread in channel.threads {
                        let item = NSMenuItem(
                            title: truncated(thread.title, limit: Self.menuTitleLimit),
                            action: #selector(openThread(_:)),
                            keyEquivalent: ""
                        )
                        item.target = self
                        item.representedObject = thread.appURL
                        submenu.addItem(item)
                    }
                }
                statusItem.submenu = submenu
                menu.addItem(statusItem)
            }
        } else if let error = threadError {
            NSLog("HumanwareOS thread data unavailable: \(error)")
            addInfo(menu, "Thread data unavailable")
        } else {
            addInfo(menu, "Loading…")
        }
    }

    private func truncated(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(max(1, limit - 1))).trimmingCharacters(in: .whitespaces) + "…"
    }

    private func statusImage(_ status: String, label: String) -> NSImage? {
        let symbol: String
        switch status {
        case "working": symbol = "arrow.triangle.2.circlepath"
        case "act": symbol = "hand.raised"
        case "scheduled": symbol = "calendar"
        case "waiting": symbol = "hourglass"
        default: symbol = "exclamationmark.triangle"
        }
        return NSImage(systemSymbolName: symbol, accessibilityDescription: label)
    }

    // MARK: Stock item helpers

    /// A section header — the real macOS 14+ primitive when available, otherwise a
    /// standard disabled item (the pre-14 stock way to show a header).
    private func addSectionHeader(_ menu: NSMenu, _ title: String) {
        if #available(macOS 14.0, *) {
            menu.addItem(NSMenuItem.sectionHeader(title: title))
        } else {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
    }

    /// A disabled informational row — the standard way to show read-only text.
    private func addInfo(_ menu: NSMenu, _ text: String) {
        let item = NSMenuItem(
            title: truncated(text, limit: Self.menuTitleLimit),
            action: nil,
            keyEquivalent: ""
        )
        item.isEnabled = false
        menu.addItem(item)
    }

    private var threadHeader: String {
        guard let snapshot = threadSnapshot, snapshot.ok else { return "Active Threads" }
        return "Active Threads: \(snapshot.activeCount)"
    }

    // MARK: NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        populate(menu)
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshThreads()
        // Best-effort focus of the in-menu field. Whether keystrokes actually
        // reach it during menu tracking is validated by `focusDiagnostics`.
        DispatchQueue.main.async { [weak self] in
            self?.focusCaptureField()
        }
    }

    // MARK: Capture

    /// Programmatically opens the menu (used by the ⌥Space hotkey when the in-menu
    /// field path is active).
    func openMenu() {
        statusItem.button?.performClick(nil)
    }

    func focusCaptureField() {
        captureField.window?.makeFirstResponder(captureField)
    }

    @objc private func captureRequested() {
        onCaptureRequested?()
    }

    @objc private func captureSubmitted() {
        let text = captureField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        captureField.stringValue = ""
        statusItem.menu?.cancelTracking()
        guard !text.isEmpty else { return }
        onSubmitNote?(text)
    }

    @objc private func recordAudioNote() { onRecordAudioNote?() }
    @objc private func openSettings() { onOpenSettings?() }

    private func refreshThreads() {
        ThreadClient.shared.fetch { [weak self] snapshot in
            DispatchQueue.main.async {
                guard let self else { return }
                if snapshot.ok {
                    self.threadSnapshot = snapshot
                    self.threadError = nil
                } else {
                    self.threadError = snapshot.error ?? "no thread data"
                }
            }
        }
    }

    // MARK: Footer actions

    @objc private func openThreads() { open(UserDefaults.standard.string(forKey: "sessionsURL") ?? "http://127.0.0.1/sessions/") }
    @objc private func openThread(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        let workspace = NSWorkspace.shared
        if workspace.urlForApplication(toOpen: url) != nil {
            workspace.open(url)
        } else {
            openThreads()
        }
    }
    @objc private func openDashboard() { open(UserDefaults.standard.string(forKey: "dashboardURL") ?? "http://127.0.0.1") }
    @objc private func checkForUpdates() { onCheckForUpdates?() }
    @objc private func startTag(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? TagChoice else { return }
        tags.start(choice)
    }
    @objc private func stopTag() { tags.stop() }
    @objc private func stopTagAt() { tags.stopAt() }
    @objc private func addTagRange() { tags.addRange() }
    @objc private func exportTags() { timeTracking.exportTagsCSV() }
    @objc private func toggleTimeTracking() { timeTracking.toggle() }
    @objc private func grantAccessibility() { timeTracking.requestAccessibilityAccess() }
    @objc private func exportActivity() { timeTracking.exportCSV() }
    @objc private func showTimeTrackingData() { timeTracking.showData() }
    @objc private func quit() { NSApp.terminate(nil) }

    private func open(_ string: String) {
        if let url = URL(string: string) { NSWorkspace.shared.open(url) }
    }

    // MARK: Focus diagnostic (headless)

    /// Pops the menu programmatically, tries to make the capture field first
    /// responder, and reports whether a field editor actually attaches during
    /// menu tracking. Written to a file and returned. This is the honest test of
    /// "can you type into the in-menu field" that a headless worker can run
    /// without synthetic keystrokes.
    func focusDiagnostics(outPath: String) {
        guard let button = statusItem.button else { return }
        var lines: [String] = []
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self else { return }
            let window = self.captureField.window
            lines.append("field.window attached: \(window != nil)")
            let becameFR = window?.makeFirstResponder(self.captureField) ?? false
            lines.append("makeFirstResponder returned: \(becameFR)")
            lines.append("window.firstResponder is the field: \(window?.firstResponder === self.captureField)")
            // currentEditor() is non-nil only when the field editor is attached,
            // i.e. the field can actually receive typed text.
            lines.append("field.currentEditor() attached (can type): \(self.captureField.currentEditor() != nil)")
            let report = lines.joined(separator: "\n")
            try? report.write(toFile: outPath, atomically: true, encoding: .utf8)
            FileHandle.standardError.write((report + "\n").data(using: .utf8)!)
            self.statusItem.menu?.cancelTracking()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { exit(0) }
        }
        button.performClick(nil)
    }

    /// Opens the menu and keeps it open (does not cancel tracking), writing the
    /// menu window's CGWindowID to `outPath` so an external `screencapture
    /// -l<id>` can grab exactly the menu for the visual review loop. Runs the
    /// window-id capture inside menu tracking via a main-queue block (GCD drains
    /// during tracking), then blocks in `performClick`.
    func showMenuForScreenshot(outPath: String) {
        guard let button = statusItem.button else { return }
        // Warm the thread cache so the screenshot shows real data, not
        // "Loading…". Spin the run loop so the async fetch completion can land.
        let deadline = Date().addingTimeInterval(3)
        while threadSnapshot == nil && threadError == nil && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, let id = self.menuWindowID() else { return }
            try? String(id).write(toFile: outPath, atomically: true, encoding: .utf8)
            NSLog("HumanwareOS: menu window id \(id)")
        }
        button.performClick(nil)
    }

    /// The on-screen window owned by this process most likely to be the open
    /// menu: highest window layer, largest area (excludes the tiny status-bar
    /// button window).
    private func menuWindowID() -> CGWindowID? {
        let pid = ProcessInfo.processInfo.processIdentifier
        guard let infos = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return nil }
        var best: (id: CGWindowID, score: Double)?
        for info in infos {
            // CGWindowList numbers bridge to NSNumber (Int); cast through NSNumber
            // so pid_t/CGWindowID (Int32/UInt32) comparisons don't silently fail.
            guard let owner = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  owner == pid,
                  let number = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let w = (bounds["Width"] as? NSNumber)?.doubleValue,
                  let h = (bounds["Height"] as? NSNumber)?.doubleValue,
                  w > 150 else { continue }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.doubleValue ?? 0
            let score = layer * 1_000_000 + w * h
            if best == nil || score > best!.score { best = (number, score) }
        }
        return best?.id
    }
}
