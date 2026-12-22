import AppKit
import Capture

/// The owner's answer before this Mac pairs, in a stock alert. Cancel is the
/// default button, so Return or Escape never pairs by accident, and Pair stays
/// disabled for a moment after the alert appears, so a click already on its
/// way when the alert opened cannot land on it.
@MainActor
enum PairingPrompt {
    static let armDelay: TimeInterval = 1

    static func ask(_ question: PairingQuestion) async -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        return alert(for: question).runModal() == .alertFirstButtonReturn
    }

    /// The alert, its Pair button disabled until `armDelay` has passed in the modal run loop.
    static func alert(for question: PairingQuestion) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = question.title
        alert.informativeText = question.detail
        let pair = alert.addButton(withTitle: question.replacing == nil ? "Pair" : "Replace")
        let cancel = alert.addButton(withTitle: "Cancel")
        pair.keyEquivalent = ""
        cancel.keyEquivalent = "\r"
        pair.isEnabled = false
        let timer = Timer(timeInterval: armDelay, repeats: false) { [weak pair] _ in MainActor.assumeIsolated { pair?.isEnabled = true } }
        RunLoop.main.add(timer, forMode: .modalPanel)
        return alert
    }

    static func tell(_ title: String, _ detail: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.runModal()
    }
}
