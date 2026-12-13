import Testing
@testable import HumanwareOS

@Test func theHintNamesTheKeysThatWorkNow() {
    #expect(CapturePanelKeys.hint(recording: false) == "⏎ Send  ·  ⌥Space Record  ·  esc Close")
    #expect(CapturePanelKeys.hint(recording: true) == "⏎ Stop and send")
}

@Test func optionSpaceOpensRecordsStopsOrLeavesTheTextAlone() {
    func action(showing: Bool, recording: Bool, empty: Bool) -> CapturePanelKeys.HotKeyAction {
        CapturePanelKeys.hotKeyAction(panelShowing: showing, recording: recording, fieldEmpty: empty)
    }
    #expect(action(showing: false, recording: false, empty: true) == .open, "never records from outside the panel")
    #expect(action(showing: false, recording: false, empty: false) == .open)
    #expect(action(showing: true, recording: false, empty: true) == .record)
    #expect(action(showing: true, recording: false, empty: false) == .keep, "typed text stays")
    #expect(action(showing: true, recording: true, empty: true) == .stop)
    #expect(action(showing: false, recording: true, empty: true) == .stop, "stops even when the panel is hidden")
}
