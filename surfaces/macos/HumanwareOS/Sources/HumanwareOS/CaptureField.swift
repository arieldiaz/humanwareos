import AppKit
import Capture
import HumanwareKit
import UniformTypeIdentifiers

/// The ⌥Space capture surface: a centered, Spotlight-style floating panel with
/// one text field and two direct actions: a microphone records an audio note and
/// a plus imports media. The microphone becomes the stop control while recording.
///
/// ⏎ sends the text as a note and closes; Esc closes. Notes and audio notes go
/// to capture intake (`MacCapture`), like the iPhone's. Whatever is not sent,
/// and why, comes back here in plain words. Imported media enter the external
/// stream inbox and are picked up by the existing local ingest pipeline.
final class CaptureField: NSPanel, NSTextFieldDelegate, NSWindowDelegate {
    private let capture: MacCapture
    private let field = NSTextField()
    private let recordButton = NSButton()
    private let importButton = NSButton()
    private var statusReset: DispatchWorkItem?

    private static let panelSize = NSSize(width: 620, height: 68)
    private static let defaultPlaceholder = "Capture anything…"

    /// Recording started or ended, for the status menu.
    var onRecordingChange: (() -> Void)?

    init(capture: MacCapture) {
        self.capture = capture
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
        content.addSubview(recordButton)
        content.addSubview(importButton)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            field.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            field.trailingAnchor.constraint(equalTo: recordButton.leadingAnchor, constant: -14),
            recordButton.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            recordButton.widthAnchor.constraint(equalToConstant: 36),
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
        setPlaceholder(nil)
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
        makeFirstResponder(field)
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
        setPlaceholder("Recording… stop with the button or Esc")
        field.isEnabled = false
        importButton.isEnabled = false
        recordButton.image = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: "Stop recording")
        recordButton.contentTintColor = .systemRed
        recordButton.toolTip = "Stop recording"
        recordButton.setAccessibilityLabel("Stop recording")
        onRecordingChange?()
    }

    /// Saved on this Mac, by Stop or by interruption; sending follows and reports through `show`.
    private func recordingEnded(_ manifest: RecordingManifest) {
        restoreRecordButton()
        field.isEnabled = true
        importButton.isEnabled = true
        if let interruption = manifest.interruption {
            showStatus("Recording stopped: \(interruption) Sending what was saved…", activate: false)
        } else {
            showStatus("Audio note saved. Sending…", activate: false)
        }
        if isKeyWindow { makeFirstResponder(field) }
        onRecordingChange?()
    }

    private func restoreRecordButton() {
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

    private func showStatus(_ text: String, detail: String? = nil, activate: Bool, seconds: TimeInterval = 4) {
        statusReset?.cancel()
        if !isVisible { positionOnActiveScreen(nil) }
        if activate {
            NSApp.activate(ignoringOtherApps: true)
            makeKeyAndOrderFront(nil)
        } else {
            orderFrontRegardless()
        }
        setPlaceholder(text)
        field.toolTip = detail ?? text
        let reset = DispatchWorkItem { [weak self] in
            guard let self else { return }
            field.toolTip = nil
            if capture.isRecording { return }
            setPlaceholder(nil)
            if !isKeyWindow { orderOut(nil) }
        }
        statusReset = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: reset)
    }

    /// A status line in a smaller secondary font, so a full sentence fits; nil restores the prompt.
    private func setPlaceholder(_ status: String?) {
        guard let status else {
            field.placeholderAttributedString = nil
            field.placeholderString = Self.defaultPlaceholder
            return
        }
        field.placeholderAttributedString = NSAttributedString(string: status, attributes: [
            .font: NSFont.systemFont(ofSize: 14),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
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
