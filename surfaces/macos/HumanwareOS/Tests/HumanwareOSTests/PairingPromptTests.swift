import AppKit
import Capture
import Foundation
import Testing
@testable import HumanwareOS

@MainActor @Test func thePairButtonWaitsAMomentAndCancelIsTheDefault() {
    let alert = PairingPrompt.alert(for: PairingQuestion(origin: "os.example.com", captureHost: "intake.example.com", replacing: nil))
    #expect(alert.messageText == "Pair this Mac with os.example.com?")
    #expect(alert.informativeText.contains("intake.example.com"))
    let (pair, cancel) = (alert.buttons[0], alert.buttons[1])
    #expect(pair.title == "Pair" && cancel.title == "Cancel")
    #expect(cancel.keyEquivalent == "\r" && pair.keyEquivalent.isEmpty, "Return cancels")
    #expect(!pair.isEnabled, "a click already on its way cannot pair")
    #expect(Thread.isMainThread)
    spin(PairingPrompt.armDelay / 2)
    #expect(!pair.isEnabled)
    spin(PairingPrompt.armDelay)
    #expect(pair.isEnabled, "Pair is enabled once the moment has passed in the alert's run loop")
}

/// Runs the main run loop in the mode a modal alert runs it in, for `seconds`.
@MainActor private func spin(_ seconds: TimeInterval) {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline { RunLoop.main.run(mode: .modalPanel, before: deadline) }
}
