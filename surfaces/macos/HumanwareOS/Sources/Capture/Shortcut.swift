import Carbon.HIToolbox
import Foundation

/// A global key combination as Carbon's `RegisterEventHotKey` takes it.
public struct KeyCombo: Codable, Equatable, Sendable {
    public let keyCode: UInt32
    /// Carbon modifier bits (`cmdKey`, `shiftKey`, `optionKey`, `controlKey`) only.
    public let modifiers: UInt32
    /// What the key showed when it was recorded, for display.
    public let key: String

    public init(keyCode: UInt32, modifiers: UInt32, key: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers & UInt32(cmdKey | shiftKey | optionKey | controlKey)
        self.key = key
    }

    /// The app's own shortcuts: ⌥Space opens the capture panel, ⌃⌥T the menu.
    public static let capture = KeyCombo(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey), key: "Space")
    public static let tags = KeyCombo(keyCode: UInt32(kVK_ANSI_T), modifiers: UInt32(controlKey | optionKey), key: "T")

    /// `⌃⌥⇧⌘R`, in the order macOS menus use.
    public var title: String {
        let glyphs: [(Int, String)] = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
        return glyphs.filter { modifiers & UInt32($0.0) != 0 }.map(\.1).joined() + key
    }

    /// The same keys, whatever was shown for them.
    func collides(with other: KeyCombo) -> Bool { keyCode == other.keyCode && modifiers == other.modifiers }
}

/// The optional global shortcut for Record Audio Note: unset until the owner
/// records one, kept in the app's defaults.
public struct RecordShortcut {
    public enum Problem: Error, Equatable {
        /// Without ⌘, ⌃ or ⌥ the key would stop typing everywhere.
        case needsModifier
        /// ⌥Space or ⌃⌥T, which the app already uses.
        case inUse(KeyCombo)

        public var text: String {
            switch self {
            case .needsModifier: "Use ⌘, ⌃ or ⌥ with the key."
            case .inUse(let combo): "\(combo.title) is already a HumanwareOS shortcut."
            }
        }
    }

    public static let defaultsKey = "recordAudioNoteShortcut"
    public static let reserved = [KeyCombo.capture, KeyCombo.tags]

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public var current: KeyCombo? {
        defaults.data(forKey: Self.defaultsKey).flatMap { try? JSONDecoder().decode(KeyCombo.self, from: $0) }
    }

    /// Stores `combo`, or clears the shortcut for nil. A refused combination changes nothing.
    public func set(_ combo: KeyCombo?) throws {
        guard let combo else { return defaults.removeObject(forKey: Self.defaultsKey) }
        try Self.check(combo)
        defaults.set(try JSONEncoder().encode(combo), forKey: Self.defaultsKey)
    }

    public static func check(_ combo: KeyCombo) throws {
        guard combo.modifiers & UInt32(cmdKey | optionKey | controlKey) != 0 else { throw Problem.needsModifier }
        if let taken = reserved.first(where: combo.collides) { throw Problem.inUse(taken) }
    }
}
