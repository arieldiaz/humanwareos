import AppKit
import Capture
import Carbon.HIToolbox
import HumanwareKit
import UniformTypeIdentifiers

/// What the capture panel's keys do right now, apart from any window so it can be tested.
enum CapturePanelKeys {
    /// The small line under the field: the keys that work now.
    static func hint(recording: Bool) -> String {
        recording ? "⏎ Stop and send" : "⏎ Send  ·  ⌥Space Record  ·  esc Close"
    }

    enum HotKeyAction: Equatable {
        /// Show the panel for typing; never starts recording.
        case open
        /// Start an audio note at once.
        case record
        /// Stop the recording and send it.
        case stop
        /// Leave the panel and its text as they are.
        case keep
    }

    /// What ⌥Space does. `panelShowing` means showing for input (key), not a passing notice.
    static func hotKeyAction(panelShowing: Bool, recording: Bool, fieldEmpty: Bool) -> HotKeyAction {
        if recording { return .stop }
        guard panelShowing else { return .open }
        return fieldEmpty ? .record : .keep
    }
}

/// The ⌥Space capture surface: a centered, Spotlight-style floating panel with
/// one text field and two direct actions: a microphone records an audio note and
/// a plus imports media. The microphone becomes the labelled stop control while
/// recording. A small line under the field names the keys that work now.
///
/// ⏎ sends the text as a note and closes; Esc closes; ⌥Space again, with the
/// field empty, records, and while recording ⏎, Esc or ⌥Space stop and send it
/// and the panel leaves. Notes and audio notes go
/// to capture intake (`MacCapture`), like the iPhone's. Whatever is not sent,
/// and why, comes back here in plain words. Imported media enter the external
/// stream inbox and are picked up by the existing local ingest pipeline.
final class CaptureField: NSPanel, NSTextFieldDelegate, NSWindowDelegate {
    private let capture: MacCapture
    private let field = NSTextField()
    private let recordButton = NSButton()
    private let importButton = NSButton()
    private let hintLabel = NSTextField(labelWithString: "")
    private let recordWidth: NSLayoutConstraint
    private var statusReset: DispatchWorkItem?

    private static let panelSize = NSSize(width: 620, height: 82)
    private static let defaultPlaceholder = "Capture anything…"

    /// Recording started or ended, for the status menu.
    var onRecordingChange: (() -> Void)?

    init(capture: MacCapture) {
        self.capture = capture
        recordWidth = recordButton.widthAnchor.constraint(equalToConstant: 36)
        super.init(
            contentRect: NSRect(origin: .zero, size: Self.panelSize),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: true
        )
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        delegate = self

        field.placeholderString = Self.defaultPlaceholder
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 20)
        field.delegate = self
        field.target = self
        field.action = #selector(submit)
        field.translatesAutoresizingMaskIntoConstraints = false

        recordButton.bezelStyle = .circular
        recordButton.controlSize = .large
        recordButton.target = self
        recordButton.action = #selector(toggleRecording)
        recordButton.translatesAutoresizingMaskIntoConstraints = false
        restoreRecordButton()

        hintLabel.font = .systemFont(ofSize: 12)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        showHint()

        importButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "Import file")
        importButton.bezelStyle = .circular
        importButton.controlSize = .large
        importButton.target = self
        importButton.action = #selector(importFile)
        importButton.toolTip = "Import file"
        importButton.setAccessibilityLabel("Import file")
        importButton.translatesAutoresizingMaskIntoConstraints = false

        let content = NSVisualEffectView(frame: NSRect(origin: .zero, size: Self.panelSize))
        content.material = .hudWindow
        content.blendingMode = .behindWindow
        content.state = .active
        content.wantsLayer = true
        content.layer?.cornerRadius = 17
        content.layer?.masksToBounds = true
        content.addSubview(field)
        content.addSubview(hintLabel)
        content.addSubview(recordButton)
        content.addSubview(importButton)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            field.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            field.trailingAnchor.constraint(equalTo: recordButton.leadingAnchor, constant: -14),
            hintLabel.leadingAnchor.constraint(equalTo: field.leadingAnchor, constant: 4),
            hintLabel.trailingAnchor.constraint(equalTo: field.trailingAnchor),
            hintLabel.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 4),
            recordButton.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            recordWidth,
            recordButton.heightAnchor.constraint(equalToConstant: 36),
            importButton.leadingAnchor.constraint(equalTo: recordButton.trailingAnchor, constant: 8),
            importButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            importButton.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            importButton.widthAnchor.constraint(equalToConstant: 36),
            importButton.heightAnchor.constraint(equalToConstant: 36),
        ])
        contentView = content

        capture.onNotice = { [weak self] notice in self?.show(notice) }
        capture.onRecordingEnded = { [weak self] manifest in self?.recordingEnded(manifest) }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func present(relativeTo anchor: NSStatusBarButton?) {
        positionOnActiveScreen(anchor)
        statusReset?.cancel()
        showHint()
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
        makeFirstResponder(field)
    }

    /// ⌥Space: open the panel, or from inside it start or stop an audio note.
    func hotKeyPressed(relativeTo anchor: NSStatusBarButton?) {
        let typed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        switch CapturePanelKeys.hotKeyAction(panelShowing: isVisible && isKeyWindow, recording: capture.isRecording,
                                             fieldEmpty: typed.isEmpty) {
        case .open: present(relativeTo: anchor)
        case .record, .stop: toggleRecording()
        case .keep: break
        }
    }

    @objc private func submit() {
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        field.stringValue = ""
        orderOut(nil)
        guard !text.isEmpty else { return }
        send(text)
    }

    /// Sends a typed note, from this panel or the in-menu field.
    func send(_ text: String) {
        Task { await capture.note(text) }
    }

    // MARK: - Audio notes

    /// The panel's microphone, the status menu's Record Audio Note and the optional shortcut all come here.
    @objc func toggleRecording() {
        if capture.isRecording {
            Task { await capture.stopRecording() }
        } else {
            Task { await beginRecording() }
        }
    }

    private func beginRecording() async {
        do {
            try await capture.startRecording()
        } catch VoiceRecorder.Failure.microphoneDenied {
            return showStatus("Allow HumanwareOS in System Settings › Privacy & Security › Microphone.", activate: true)
        } catch {
            return showStatus(error.localizedDescription, activate: true)
        }
        if !isVisible {
            positionOnActiveScreen(nil)
            NSApp.activate(ignoringOtherApps: true)
            makeKeyAndOrderFront(nil)
        }
        statusReset?.cancel()
        field.stringValue = ""
        field.placeholderString = "Recording…"
        field.isEnabled = false
        makeFirstResponder(nil)
        importButton.isEnabled = false
        recordButton.bezelStyle = .rounded
        recordWidth.constant = 84
        recordButton.image = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: "Stop recording")
        recordButton.imagePosition = .imageLeading
        recordButton.attributedTitle = NSAttributedString(string: "Stop ⏎", attributes: [
            .foregroundColor: NSColor.systemRed,
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
        ])
        recordButton.contentTintColor = .systemRed
        recordButton.toolTip = "Stop recording"
        recordButton.setAccessibilityLabel("Stop recording")
        showHint()
        onRecordingChange?()
    }

    /// Saved on this Mac, by Stop or by interruption; sending follows and reports through `show`.
    /// A normal stop takes the panel away; an interruption says so first, then leaves by itself.
    private func recordingEnded(_ manifest: RecordingManifest) {
        restoreRecordButton()
        field.isEnabled = true
        field.placeholderString = Self.defaultPlaceholder
        importButton.isEnabled = true
        statusReset?.cancel()
        if let interruption = manifest.interruption {
            showStatus("Recording stopped: \(interruption) Sending what was saved…", activate: false, hidesWhenKey: true)
            if isKeyWindow { makeFirstResponder(field) }
        } else {
            showHint()
            orderOut(nil)
        }
        onRecordingChange?()
    }

    private func restoreRecordButton() {
        recordButton.bezelStyle = .circular
        recordWidth.constant = 36
        recordButton.imagePosition = .imageOnly
        recordButton.attributedTitle = NSAttributedString(string: "")
        recordButton.image = NSImage(systemSymbolName: "mic", accessibilityDescription: "Record audio note")
        recordButton.contentTintColor = nil
        recordButton.toolTip = "Record audio note"
        recordButton.setAccessibilityLabel("Record audio note")
    }

    // MARK: - What happened to a capture

    /// A capture's one notice. "Sent" is said only to a panel that is already
    /// showing; anything not sent brings the panel up, without taking focus.
    private func show(_ notice: CaptureNotice) {
        NSLog("HumanwareOS capture: \(notice.text)\(notice.detail.map { " (\($0))" } ?? "")")
        guard notice.isProblem || isVisible else { return }
        showStatus(notice.text, detail: notice.detail, activate: false, seconds: notice.isProblem ? 8 : 2)
    }

    private func showStatus(_ text: String, detail: String? = nil, activate: Bool, seconds: TimeInterval = 4,
                            hidesWhenKey: Bool = false) {
        statusReset?.cancel()
        if !isVisible { positionOnActiveScreen(nil) }
        if activate {
            NSApp.activate(ignoringOtherApps: true)
            makeKeyAndOrderFront(nil)
        } else {
            orderFrontRegardless()
        }
        hintLabel.stringValue = text
        hintLabel.toolTip = detail ?? text
        let reset = DispatchWorkItem { [weak self] in
            guard let self else { return }
            hintLabel.toolTip = nil
            showHint()
            if capture.isRecording { return }
            if hidesWhenKey || !isKeyWindow { orderOut(nil) }
        }
        statusReset = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: reset)
    }

    /// The keys that work now, under the field; a status line replaces it while shown.
    private func showHint() {
        hintLabel.stringValue = CapturePanelKeys.hint(recording: capture.isRecording)
        hintLabel.toolTip = nil
    }

    // MARK: - Import

    @objc private func importFile() {
        let picker = NSOpenPanel()
        picker.title = "Import to HumanwareOS"
        picker.prompt = "Import"
        picker.allowsMultipleSelection = false
        picker.canChooseDirectories = false
        picker.allowedContentTypes = [.audio, .image, .movie]
        picker.begin { [weak self] response in
            guard response == .OK, let source = picker.url else { return }
            do {
                let destination = try self?.captureDestination(
                    extension: source.pathExtension,
                    prefix: "humanwareos-import"
                )
                guard let destination else { return }
                try FileManager.default.copyItem(at: source, to: destination)
                self?.showStatus("Imported \(source.lastPathComponent)", activate: true, seconds: 2)
            } catch {
                self?.showStatus("Couldn’t import that file", activate: true, seconds: 2)
                NSLog("HumanwareOS file import failed: \(error.localizedDescription)")
            }
        }
    }

    private func captureDestination(extension fileExtension: String, prefix: String) throws -> URL {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("humanware-data/working/inbox/recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let suffix = fileExtension.isEmpty ? "" : ".\(fileExtension.lowercased())"
        return directory.appendingPathComponent("\(prefix)-\(formatter.string(from: Date()))\(suffix)")
    }

    // MARK: - Window

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            if capture.isRecording { Task { await capture.stopRecording() } }
            field.stringValue = ""
            orderOut(nil)
            return true
        }
        return false
    }

    /// ⏎ while recording: the field is disabled then, so the panel takes the key.
    override func sendEvent(_ event: NSEvent) {
        let returnKeys = [UInt16(kVK_Return), UInt16(kVK_ANSI_KeypadEnter)]
        if event.type == .keyDown, capture.isRecording, returnKeys.contains(event.keyCode) {
            Task { await capture.stopRecording() }
            return
        }
        super.sendEvent(event)
    }

    /// Esc while recording, when the field is disabled and cannot take it.
    override func cancelOperation(_ sender: Any?) {
        if capture.isRecording { Task { await capture.stopRecording() } }
        orderOut(nil)
    }

    func windowDidResignKey(_ notification: Notification) {
        if !capture.isRecording { orderOut(nil) }
    }

    private func positionOnActiveScreen(_ anchor: NSStatusBarButton?) {
        let size = frame.size
        guard let screen = anchor?.window?.screen ?? NSScreen.main else {
            center()
            return
        }
        let visible = screen.visibleFrame
        let x = visible.midX - size.width / 2
        let y = visible.midY - size.height / 2
        setFrameOrigin(NSPoint(x: x, y: y))
    }
}
