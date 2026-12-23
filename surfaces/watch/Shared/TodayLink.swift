import Foundation
import HumanwareKit

/// What the Watch app and the Protein complication agree on: the widget's
/// kind, and the Keychain item through which the app hands the complication
/// today's protein (the iPhone relays it; `WatchTodayUpdate`). Compiled into
/// the app and the complication.
enum TodayLink {
    static let kind = "humanware.watch.protein"

    /// The Watch app's own access group, named in both targets' entitlements
    /// and Info.plists; nil in a build where it did not resolve, which has no
    /// signature to share anything under.
    static var store: WatchTodayStore {
        let group = (Bundle.main.infoDictionary?["Humanware"] as? [String: Any])?["TodayKeychainGroup"] as? String
        return WatchTodayStore(accessGroup: group.flatMap { $0.isEmpty || $0.contains("$(") ? nil : $0 })
    }
}
