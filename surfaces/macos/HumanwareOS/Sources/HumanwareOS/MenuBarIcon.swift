import AppKit

/// The menu bar icon: the system's sailboat symbol, drawn as a template so it
/// follows the menu bar's light and dark appearance. The app icon is an opaque
/// square, so it cannot serve as a silhouette.
enum MenuBarIcon {
    static func image(pointSize: CGFloat) -> NSImage {
        let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
        let symbol = NSImage(systemSymbolName: "sailboat.fill", accessibilityDescription: "Helm")
            ?? NSImage(systemSymbolName: "sparkles", accessibilityDescription: "Helm")!
        let image = symbol.withSymbolConfiguration(configuration) ?? symbol
        image.isTemplate = true
        return image
    }
}
