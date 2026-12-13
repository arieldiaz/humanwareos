import AppKit
import Capture
import Carbon.HIToolbox
import HumanwareKit

/// Settings: this Mac's enrollment, and the optional Record Audio Note
/// shortcut. Stock AppKit controls in one small window.
final class SettingsWindow: NSWindowController {
    private let capture: MacCapture
    private let shortcut: RecordShortcut
    /// Registers the stored shortcut and says whether macOS accepted it.
    private let applyShortcut: () -> Bool

    private let enrollmentLabel = SettingsWindow.wrapping("")
    private let codeField = NSSecureTextField()
    private let enrollButton = NSButton(title: "Enroll", target: nil, action: nil)
    private let removeButton = NSButton(title: "Remove from This Mac…", target: nil, action: nil)
    private let enrollmentMessage = SettingsWindow.wrapping("")
    private let shortcutLabel = NSTextField(labelWithString: "")
    private let recordButton = NSButton(title: "Record Shortcut", target: nil, action: nil)
    private let clearButton = NSButton(title: "Clear", target: nil, action: nil)
    private let shortcutMessage = SettingsWindow.wrapping("")
    private var keyMonitor: Any?

    init(capture: MacCapture, shortcut: RecordShortcut, applyShortcut: @escaping () -> Bool) {
        self.capture = capture
        self.shortcut = shortcut
        self.applyShortcut = applyShortcut
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 300),
                              styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.title = "HumanwareOS Settings"
        window.isReleasedWhenClosed = false
        super.init(window: window)

        codeField.placeholderString = "Paste the enrollment code"
        codeField.target = self
        codeField.action = #selector(enroll)
        enrollButton.target = self
        enrollButton.action = #selector(enroll)
        enrollButton.keyEquivalent = "\r"
        removeButton.target = self
        removeButton.action = #selector(remove)
        recordButton.target = self
        recordButton.action = #selector(recordShortcut)
        clearButton.target = self
        clearButton.action = #selector(clearShortcut)

        let stack = NSStackView(views: [
            Self.header("Enrollment"),
            enrollmentLabel,
            codeField,
            NSStackView(views: [enrollButton, removeButton]),
            enrollmentMessage,
            Self.separator(),
            Self.header("Record Audio Note Shortcut"),
            NSStackView(views: [shortcutLabel, recordButton, clearButton]),
            shortcutMessage,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            content.widthAnchor.constraint(equalToConstant: 460),
            codeField.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            enrollmentLabel.widthAnchor.constraint(equalTo: codeField.widthAnchor),
            enrollmentMessage.widthAnchor.constraint(equalTo: codeField.widthAnchor),
            shortcutMessage.widthAnchor.constraint(equalTo: codeField.widthAnchor),
        ])
        window.contentView = content
        refresh()
    }

    required init?(coder: NSCoder) { nil }

    func present() {
        refresh()
        NSApp.activate(ignoringOtherApps: true)
        window?.center()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    private func refresh() {
        if let credential = capture.credential {
            enrollmentLabel.stringValue = "This Mac is enrolled as “\(credential.device)”. Notes and audio notes go to \(credential.host ?? "its capture host")."
        } else {
            enrollmentLabel.stringValue = "This Mac is not enrolled, so captures wait here. Open /enroll/ on your private domain, enter this Mac’s own token, then copy the code text and paste it below."
        }
        removeButton.isEnabled = capture.credential != nil
        enrollButton.title = capture.credential == nil ? "Enroll" : "Replace"
        shortcutLabel.stringValue = shortcut.current?.title ?? "None"
        clearButton.isEnabled = shortcut.current != nil
    }

    // MARK: Enrollment

    @objc private func enroll() {
        let code = codeField.stringValue
        guard !code.isEmpty else { return }
        Task {
            do {
                try await capture.enroll(code: code)
                codeField.stringValue = ""
                say(enrollmentMessage, "Enrolled. Captures waiting on this Mac are being sent.")
            } catch EnrollmentPayload.Failure.invalidHost(let host) {
                say(enrollmentMessage, "That code names “\(host)”, which is not a capture host.", problem: true)
            } catch is EnrollmentPayload.Failure {
                say(enrollmentMessage, "That is not an enrollment code. Copy the code text from the enroll page.", problem: true)
            } catch {
                say(enrollmentMessage, "The credential could not be saved in the Keychain.", problem: true)
            }
            refresh()
        }
    }

    @objc private func remove() {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Remove this Mac’s credential?"
        alert.informativeText = "Captures will wait on this Mac until it is enrolled again. To revoke the credential, delete its token at the edge."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            do {
                try capture.unenroll()
                say(enrollmentMessage, "Removed from this Mac.")
            } catch {
                say(enrollmentMessage, "The credential could not be removed from the Keychain.", problem: true)
            }
            refresh()
        }
    }

    // MARK: Shortcut

    @objc private func recordShortcut() {
        guard keyMonitor == nil else { return stopListening() }
        recordButton.title = "Type the Shortcut…"
        say(shortcutMessage, "Press the keys, or Esc to cancel.")
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.recorded(event)
            return nil
        }
    }

    private func recorded(_ event: NSEvent) {
        stopListening()
        if event.keyCode == UInt16(kVK_Escape) { return say(shortcutMessage, "") }
        let combo = KeyCombo(keyCode: UInt32(event.keyCode), modifiers: Self.carbonModifiers(event.modifierFlags),
                             key: Self.keyName(event))
        do {
            try shortcut.set(combo)
        } catch let problem as RecordShortcut.Problem {
            return say(shortcutMessage, problem.text, problem: true)
        } catch {
            return say(shortcutMessage, "The shortcut could not be saved.", problem: true)
        }
        refresh()
        if applyShortcut() {
            say(shortcutMessage, "\(combo.title) starts and stops an audio note.")
        } else {
            say(shortcutMessage, "macOS refused \(combo.title); another app may use it. Choose another.", problem: true)
        }
    }

    private func stopListening() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        recordButton.title = "Record Shortcut"
    }

    @objc private func clearShortcut() {
        try? shortcut.set(nil)
        _ = applyShortcut()
        say(shortcutMessage, "")
        refresh()
    }

    // MARK: Helpers

    private func say(_ label: NSTextField, _ text: String, problem: Bool = false) {
        label.stringValue = text
        label.textColor = problem ? .systemRed : .secondaryLabelColor
    }

    private static func header(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        return label
    }

    private static func wrapping(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.textColor = .secondaryLabelColor
        return label
    }

    private static func separator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        return box
    }

    static func carbonModifiers(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var modifiers = 0
        if flags.contains(.command) { modifiers |= cmdKey }
        if flags.contains(.shift) { modifiers |= shiftKey }
        if flags.contains(.option) { modifiers |= optionKey }
        if flags.contains(.control) { modifiers |= controlKey }
        return UInt32(modifiers)
    }

    static func keyName(_ event: NSEvent) -> String {
        let named: [Int: String] = [
            kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
            kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
            kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
            kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
        ]
        if let name = named[Int(event.keyCode)] { return name }
        let characters = event.charactersIgnoringModifiers?.uppercased() ?? ""
        return characters.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Key \(event.keyCode)" : characters
    }
}
