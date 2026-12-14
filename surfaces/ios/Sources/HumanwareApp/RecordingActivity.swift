import Foundation
#if canImport(ActivityKit) && os(iOS)
import ActivityKit
#endif

/// Starts and ends the recording's Live Activity. A recording started by the
/// recording intent needs it, or iOS stops the recording; one started in the
/// app shows it too, so the Lock Screen offers Stop either way. `start`
/// reports why it could not start, and `onLost` reports an activity that
/// ended while the recording it belongs to still runs; the caller keeps
/// recording either way, so no words are lost.
@MainActor
final class RecordingActivity {
    /// Live Activities are turned off for this app in Settings.
    struct TurnedOff: LocalizedError, CustomNSError {
        static let errorDomain = "HumanwareApp.RecordingActivity"
        var errorCode: Int { 1 }
        var errorDescription: String? { "Live Activities are turned off for this app." }
    }

    /// Called with the activity's state when it ended or was dismissed while still wanted.
    var onLost: ((String) -> Void)?

    #if canImport(ActivityKit) && os(iOS)
    private var current: Activity<RecordingActivityAttributes>?
    #endif

    static var areEnabled: Bool {
        #if canImport(ActivityKit) && os(iOS)
        ActivityAuthorizationInfo().areActivitiesEnabled
        #else
        false
        #endif
    }

    /// Throws `TurnedOff`, or ActivityKit's own error, when it cannot start.
    func start(startedAt: Date) throws {
        #if canImport(ActivityKit) && os(iOS)
        guard current == nil else { return }
        guard Self.areEnabled else { throw TurnedOff() }
        let content = ActivityContent(state: RecordingActivityAttributes.ContentState(startedAt: startedAt), staleDate: nil)
        let activity = try Activity.request(attributes: RecordingActivityAttributes(), content: content, pushType: nil)
        current = activity
        Task { [weak self] in
            for await state in activity.activityStateUpdates where state == .ended || state == .dismissed {
                guard let self, self.current?.id == activity.id else { return }
                self.current = nil
                self.onLost?("\(state)")
                return
            }
        }
        #endif
    }

    /// Moves the clock to when the microphone really started.
    func update(startedAt: Date) {
        #if canImport(ActivityKit) && os(iOS)
        guard let id = current?.id else { return }
        let content = ActivityContent(state: RecordingActivityAttributes.ContentState(startedAt: startedAt), staleDate: nil)
        Task.detached {
            for activity in Activity<RecordingActivityAttributes>.activities where activity.id == id {
                await activity.update(content)
            }
        }
        #endif
    }

    func end() {
        #if canImport(ActivityKit) && os(iOS)
        guard let id = current?.id else { return }
        current = nil
        Task.detached { await Self.end(ids: [id]) }
        #endif
    }

    /// Ends every recording activity, for launch: no recording runs in a new process.
    func endAll() {
        #if canImport(ActivityKit) && os(iOS)
        current = nil
        let ids = Set(Activity<RecordingActivityAttributes>.activities.map(\.id))
        Task.detached { await Self.end(ids: ids) }
        #endif
    }

    #if canImport(ActivityKit) && os(iOS)
    private nonisolated static func end(ids: Set<String>) async {
        for activity in Activity<RecordingActivityAttributes>.activities where ids.contains(activity.id) {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }
    #endif
}
