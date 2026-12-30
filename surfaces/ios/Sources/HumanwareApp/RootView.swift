import HumanwareKit
import HumanwareShared
import SwiftUI

/// The whole app: three screens. Home is the day and the week at a glance, Helm
/// is the private domain's own pages, and Actions is every capture on one page.
/// Settings is one sheet over all three.
public struct RootView: View {
    @State private var center: CaptureCenter
    @State private var threads: ThreadsModel
    @State private var dashboard: DashboardModel
    @State private var health: HealthSync
    @State private var player = RecordingPlayer()
    @State private var tab = Tab.home
    /// A quick action on its way to the Actions screen.
    @State private var action: CaptureAction?
    /// An action that arrived while Settings was open, done once it has closed.
    @State private var deferred: CaptureAction?
    @State private var showingSettings = false
    @State private var fromKeyboard: CaptureAction?
    @Environment(\.scenePhase) private var phase
    private let helm: URL

    enum Tab { case home, helm, actions }

    /// `center` lives as long as the app, so a recording started from the
    /// Lock Screen before this screen existed is the one it shows.
    /// `onFeed` hears of each successful read of the dashboard feed.
    public init(center: CaptureCenter, onFeed: (@MainActor (DashboardSnapshot) -> Void)? = nil) {
        let environment = center.environment
        _center = State(initialValue: center)
        _threads = State(initialValue: ThreadsModel(endpoint: environment.configuration.threadsURL, cache: environment.threadCache))
        _dashboard = State(initialValue: DashboardModel(endpoint: environment.configuration.dashboardURL, cache: environment.dashboardCache,
                                                  onRead: onFeed))
        _health = State(initialValue: HealthSync(center: center))
        helm = environment.configuration.todayURL
    }

    public var body: some View {
        TabView(selection: $tab) {
            HomeView(dashboard: dashboard) { showingSettings = true }
                .tabItem { Label("Home", systemImage: "house") }.tag(Tab.home)
            HelmView(threads: threads, page: helm).tabItem { Label("Helm", systemImage: "sailboat") }.tag(Tab.helm)
            // The badge is the only thing a capture that was not accepted shows outside Actions and Settings.
            CaptureView(center: center, player: player, action: $action) { showingSettings = true }
                .tabItem { Label("Actions", systemImage: "square.grid.2x2") }.tag(Tab.actions)
                .badge(center.refusedNotes.count)
        }
        // A sheet asked for while another is closing is dropped, so an action that arrives over Settings waits for the close.
        .sheet(isPresented: $showingSettings, onDismiss: { if let next = deferred { deferred = nil; action = next } }) {
            SettingsView(center: center, dashboard: dashboard, health: health, player: player)
        }
        .onChange(of: center.recorder.isRecording, initial: true) { _, recording in
            if recording { tab = .actions }
        }
        // `initial` covers a cold launch, when the request was made before this screen existed.
        .onChange(of: center.requested, initial: true) { _, requested in
            guard let requested else { return }
            center.requested = nil
            tab = .actions
            if showingSettings {
                deferred = requested
                showingSettings = false
            } else {
                action = requested
            }
        }
        // A tile of the Home Screen widget, at a cold launch too.
        .onOpenURL { link in
            if let action = CaptureAction(link: link) { center.open(action) }
        }
        .confirmationDialog("Continue keyboard capture?", isPresented: Binding(
            get: { fromKeyboard != nil }, set: { if !$0 { fromKeyboard = nil } }
        ), titleVisibility: .visible, presenting: fromKeyboard) { item in
            Button(item.title) { center.open(item) }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: phase, initial: true) { _, phase in
            // Coming forward: hand over recordings, and send now what waits, including retries in their backoff.
            guard phase == .active else { return }
            #if os(iOS)
            Task { fromKeyboard = await center.keyboardHandoff() }
            #endif
            center.handOverRecordings(now: true)
            Task { await dashboard.load() }
            // Apple Health, when the permission was asked and the last read is over half an hour old.
            Task { await health.syncIfDue() }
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
