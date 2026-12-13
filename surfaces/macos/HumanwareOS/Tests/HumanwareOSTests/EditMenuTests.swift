import AppKit
import Testing
@testable import HumanwareOS

/// Without these items AppKit gives a text field no ⌘V, so an enrollment code could not be pasted.
@MainActor @Test func theMainMenuCarriesTheStockEditCommandsForTheFirstResponder() throws {
    let main = EditMenu.make()
    #expect(main.items.map(\.title) == ["Edit"], "nothing else in the main menu")
    let edit = try #require(main.items.first?.submenu)
    let commands = edit.items.filter { !$0.isSeparatorItem }.map { item in
        "\(item.title) \(item.keyEquivalentModifierMask == .command ? "⌘" : "?")\(item.keyEquivalent) \(item.action.map(NSStringFromSelector) ?? "-")"
    }
    #expect(commands == ["Undo ⌘z undo:", "Redo ⌘Z redo:", "Cut ⌘x cut:", "Copy ⌘c copy:", "Paste ⌘v paste:", "Select All ⌘a selectAll:"])
    #expect(edit.items.allSatisfy { $0.target == nil }, "sent to the first responder")
}
