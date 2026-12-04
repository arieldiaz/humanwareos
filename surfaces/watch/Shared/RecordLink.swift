import Foundation

/// The link the complication opens: the app opens on its record screen and
/// starts recording. Compiled into the app and the complication.
enum RecordLink {
    static let url = URL(string: "humanware-watch://record")!
}
