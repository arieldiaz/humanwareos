import Foundation
#if canImport(ActivityKit) && os(iOS)
import ActivityKit
#endif

/// Starts and ends the recording's Live Activity. A recording started by the
/// recording intent needs it, or iOS stops the recording; one started in the
/// app shows it too, so the Lock Screen offers Stop either way. If Live
/// Activities are turned off for the app the recording still starts; whether
/// iOS then lets a recording started from the Lock Screen continue is for the
/// device check.
@MainActor
final class RecordingActivity {
    #if canImport(ActivityKit) && os(iOS)
    private var current: Activity<RecordingActivityAttributes>?
    #endif

    func start(startedAt: Date) {
        #if canImport(ActivityKit) && os(iOS)
        guard current == nil, ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let content = ActivityContent(state: RecordingActivityAttributes.ContentState(startedAt: startedAt), staleDate: nil)
        current = try? Activity.request(attributes: RecordingActivityAttributes(), content: content, pushType: nil)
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
