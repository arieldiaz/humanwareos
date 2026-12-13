import AppKit

/// The app's only main menu: the stock Edit commands, sent to the first
/// responder. AppKit delivers ⌘Z, ⇧⌘Z, ⌘X, ⌘C, ⌘V and ⌘A to a text field
/// through these items, so without them pasting an enrollment code or a note
/// does nothing. As an accessory app it shows no menu bar, so the menu itself
/// is never seen.
enum EditMenu {
    static func make() -> NSMenu {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let item = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        item.submenu = edit
        let main = NSMenu(title: "Main")
        main.addItem(item)
        return main
    }

    static func install() { NSApp.mainMenu = make() }
}
