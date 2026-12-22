import AppKit
import Capture

/// The owner's answer before this Mac pairs, in a stock alert. Cancel is the
/// default button, so Return or Escape never pairs by accident.
@MainActor
enum PairingPrompt {
    static func ask(_ question: PairingQuestion) async -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = question.title
        alert.informativeText = question.detail
        let pair = alert.addButton(withTitle: question.replacing == nil ? "Pair" : "Replace")
        let cancel = alert.addButton(withTitle: "Cancel")
        pair.keyEquivalent = ""
        cancel.keyEquivalent = "\r"
        return alert.runModal() == .alertFirstButtonReturn
    }

    static func tell(_ title: String, _ detail: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.runModal()
    }
}
