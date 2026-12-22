import AppKit
import Capture
import Carbon.HIToolbox
import HumanwareKit

/// Settings: this Mac's pairing, and the optional Record Audio Note
/// shortcut. Stock AppKit controls in one small window. Pairing starts on the
/// Devices page of the private domain, never here.
final class SettingsWindow: NSWindowController {
    private let capture: MacCapture
    private let shortcut: RecordShortcut
    /// Registers the stored shortcut and says whether macOS accepted it.
    private let applyShortcut: () -> Bool

    private let pairingLabel = SettingsWindow.wrapping("")
    private let unpairButton = NSButton(title: "Unpair…", target: nil, action: nil)
    private let pairingMessage = SettingsWindow.wrapping("")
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
        window.title = "Helm Settings"
        window.isReleasedWhenClosed = false
        super.init(window: window)

        unpairButton.target = self
        unpairButton.action = #selector(unpair)
        recordButton.target = self
        recordButton.action = #selector(recordShortcut)
        clearButton.target = self
        clearButton.action = #selector(clearShortcut)

        let stack = NSStackView(views: [
            Self.header("This Mac"),
            pairingLabel,
            unpairButton,
            pairingMessage,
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
            pairingLabel.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            pairingMessage.widthAnchor.constraint(equalTo: pairingLabel.widthAnchor),
            shortcutMessage.widthAnchor.constraint(equalTo: pairingLabel.widthAnchor),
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

    func refresh() {
        pairingLabel.stringValue = Self.pairingState(capture.paired)
        unpairButton.isHidden = capture.paired == nil
        shortcutLabel.stringValue = shortcut.current?.title ?? "None"
        clearButton.isEnabled = shortcut.current != nil
    }

    // MARK: Pairing

    /// The one sentence Settings shows about this Mac's pairing.
    static func pairingState(_ paired: PairedDevice?) -> String {
        guard let paired else {
            return "This Mac is not paired, so captures wait here. Open the Devices page on your private domain and click Add this Mac."
        }
        return "Paired as “\(paired.name)” with \(paired.pairedWith). Notes and audio notes go to \(paired.captureHost)."
    }

    @objc private func unpair() {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Unpair this Mac?"
        alert.informativeText = "Its key is deleted and captures wait on this Mac until it is paired again. Revoke it on the Devices page too, so the private domain stops listing it."
        alert.addButton(withTitle: "Unpair")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            do {
                try capture.unpair()
                say(pairingMessage, "Unpaired.")
            } catch {
                say(pairingMessage, "The pairing could not be removed from the Keychain.", problem: true)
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
