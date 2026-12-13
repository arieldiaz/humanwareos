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

/// FluidVoice pastes by posting ⌘V at the focused field; the key reaches it only through the installed main menu.
@MainActor @Test func installingTheMenuMakesCommandVPasteForTheFocusedField() throws {
    _ = NSApplication.shared
    EditMenu.install()
    let main = try #require(NSApp.mainMenu)
    let edit = try #require(main.items.first?.submenu)
    let paste = try #require(edit.items.first { $0.keyEquivalent == "v" && $0.keyEquivalentModifierMask == .command })
    #expect(paste.action == #selector(NSText.paste(_:)))
    #expect(paste.target == nil, "dispatched down the responder chain to the capture field")
}
