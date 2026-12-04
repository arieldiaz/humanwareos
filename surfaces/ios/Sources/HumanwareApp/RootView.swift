import HumanwareKit
import HumanwareShared
import SwiftUI

/// The whole app: three screens. Capture is first because the app opens to record.
public struct RootView: View {
    @State private var center: CaptureCenter
    @State private var threads: ThreadsModel
    @State private var tab = Tab.capture
    @Environment(\.scenePhase) private var phase
    private let today: URL

    enum Tab { case capture, today, threads }

    public init(environment: CaptureEnvironment, watchInbox: WatchInbox? = nil) {
        _center = State(initialValue: CaptureCenter(environment: environment, watchInbox: watchInbox))
        _threads = State(initialValue: ThreadsModel(endpoint: environment.configuration.threadsURL, cache: environment.threadCache))
        today = environment.configuration.todayURL
    }

    public var body: some View {
        TabView(selection: $tab) {
            CaptureView(center: center).tabItem { Label("Capture", systemImage: "mic") }.tag(Tab.capture)
            TodayView(threads: threads, page: today).tabItem { Label("Today", systemImage: "sun.max") }.tag(Tab.today)
            ThreadsView(model: threads).tabItem { Label("Threads", systemImage: "list.bullet") }.tag(Tab.threads)
        }
        .onChange(of: CaptureLaunch.shared.recordingRequested, initial: true) { _, requested in
            if requested { tab = .capture }
        }
        .onChange(of: phase, initial: true) { _, phase in
            // Coming forward is the moment to hand over recordings and send what the share sheet or an intent queued.
            guard phase == .active else { return }
            center.handOverRecordings()
        }
    }
}

/// Shown instead of the app when the build carries no usable configuration.
public struct ConfigurationProblemView: View {
    let detail: String

    public init(detail: String) { self.detail = detail }

    public var body: some View {
        ContentUnavailableView("This build is not configured", systemImage: "wrench.and.screwdriver",
                               description: Text("The instance did not supply its settings at build time (\(detail))."))
    }
}
