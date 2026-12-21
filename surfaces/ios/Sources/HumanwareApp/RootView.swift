import HumanwareKit
import HumanwareShared
import SwiftUI

/// The whole app: three screens. Home is first: the day at a glance, and the four captures under the thumb.
public struct RootView: View {
    @State private var center: CaptureCenter
    @State private var threads: ThreadsModel
    @State private var dashboard: DashboardModel
    @State private var tab = Tab.capture
    /// A quick action on its way to the Capture screen.
    @State private var action: CaptureAction?
    @Environment(\.scenePhase) private var phase
    private let today: URL

    enum Tab { case capture, today, threads }

    /// `center` lives as long as the app, so a recording started from the
    /// Lock Screen before this screen existed is the one it shows.
    public init(center: CaptureCenter) {
        let environment = center.environment
        _center = State(initialValue: center)
        _threads = State(initialValue: ThreadsModel(endpoint: environment.configuration.threadsURL, cache: environment.threadCache))
        _dashboard = State(initialValue: DashboardModel(endpoint: environment.configuration.dashboardURL, cache: environment.dashboardCache))
        today = environment.configuration.todayURL
    }

    public var body: some View {
        TabView(selection: $tab) {
            CaptureView(center: center, dashboard: dashboard, action: $action).tabItem { Label("Home", systemImage: "house") }.tag(Tab.capture)
            TodayView(threads: threads, page: today).tabItem { Label("Today", systemImage: "sun.max") }.tag(Tab.today)
            ThreadsView(model: threads).tabItem { Label("Threads", systemImage: "list.bullet") }.tag(Tab.threads)
        }
        .onChange(of: center.recorder.isRecording, initial: true) { _, recording in
            if recording { tab = .capture }
        }
        // `initial` covers a cold launch, when the request was made before this screen existed.
        .onChange(of: center.requested, initial: true) { _, requested in
            guard let requested else { return }
            center.requested = nil
            tab = .capture
            action = requested
        }
        // A tile of the Home Screen widget, at a cold launch too.
        .onOpenURL { link in
            if let action = CaptureAction(link: link) { center.open(action) }
        }
        .onChange(of: phase, initial: true) { _, phase in
            // Coming forward: hand over recordings, and send now what waits, including retries in their backoff.
            guard phase == .active else { return }
            center.handOverRecordings(now: true)
            Task { await dashboard.load() }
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
