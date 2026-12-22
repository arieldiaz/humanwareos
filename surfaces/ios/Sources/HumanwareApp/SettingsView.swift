import HumanwareKit
import HumanwareShared
import SwiftUI

/// What no screen needs at a glance: whether each source of the dashboard's
/// numbers is connected and when it last supplied data, whether this device
/// can send and what it could not, the recordings it keeps, and its credential.
struct SettingsView: View {
    @Bindable var center: CaptureCenter
    @Bindable var dashboard: DashboardModel
    @Bindable var health: HealthSync
    let player: RecordingPlayer
    @State private var removing: QueuedCapture?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(dashboard.snapshot?.sources ?? []) { source in
                        LabeledContent(source.label) {
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(source.status)
                                if let last = source.lastAt {
                                    Text("Last data \(last.formatted(.relative(presentation: .named)))").font(.caption)
                                }
                            }
                        }
                    }
                    appleHealth
                    LabeledContent("Dashboard", value: updated)
                    Link("Open the full dashboard", destination: center.environment.configuration.dashboardPageURL)
                } header: {
                    Text("Integrations and status")
                } footer: {
                    Text("The charts load on your private network. Off it, the last copy is shown with its time. Apple Health is read on this phone and sent with your other captures; iOS does not say whether you allowed it, so this shows only that it asked and what it last sent.")
                }
                Section("Sending") {
                    LabeledContent("Status", value: status)
                    ForEach(center.refusedNotes) { item in
                        HStack {
                            Label(item.rejectionMessage, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                            Spacer()
                            Button("Remove") { removing = item }.buttonStyle(.borderless)
                        }
                    }
                    NavigationLink {
                        RecordingList(center: center, player: player).navigationTitle("Recordings")
                    } label: {
                        LabeledContent("Recordings on this device", value: "\(center.recordingRows.count)")
                    }
                }
                Section("This device") {
                    NavigationLink {
                        EnrollmentView(center: center)
                    } label: {
                        LabeledContent("Credential", value: center.enrolledDevice ?? "Not enrolled")
                    }
                }
                Section("About") {
                    LabeledContent("Version", value: center.environment.configuration.clientLabel)
                }
            }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { dismiss() } }
            .task { await center.refresh(); await health.refresh() }
            .confirmationDialog("Remove this capture?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                                titleVisibility: .visible, presenting: removing) { item in
                Button("Remove", role: .destructive) { Task { await center.delete(.queued(item.id)) } }
                Button("Keep", role: .cancel) {}
            } message: { _ in
                Text("It was not accepted by your inbox. Removing deletes it from this device.")
            }
        }
    }

    /// Apple Health, read-only, with no credential. It is "asked", never "connected": iOS does not tell an app whether a read was allowed.
    @ViewBuilder private var appleHealth: some View {
        LabeledContent("Apple Health") {
            VStack(alignment: .trailing, spacing: 2) {
                if !health.isAvailable {
                    Text("Not available on this device")
                } else {
                    switch health.state.phase {
                    case .notAsked:
                        Button("Connect") { Task { await health.connect() } }.disabled(health.working)
                    case .askedNothingSent:
                        Text("Asked; nothing sent yet")
                    case .sent(let samples, let at):
                        Text("Last sent \(samples) \(samples == 1 ? "sample" : "samples")")
                        Text(at.formatted(.relative(presentation: .named))).font(.caption)
                    }
                }
                if let problem = health.problem {
                    Text(problem).font(.caption).foregroundStyle(.orange)
                }
            }
        }
        if health.isAvailable, health.state.askedAt != nil {
            Button("Sync now") { Task { await health.syncNow() } }.disabled(health.working)
        }
    }

    private var status: String {
        switch center.status {
        case .needsEnrollment: "Not enrolled"
        case .waiting: "\(center.pending.count) waiting for a connection"
        case .sending where !center.pending.isEmpty: "Sending \(center.pending.count)"
        default: center.pending.isEmpty ? "Nothing waiting" : "\(center.pending.count) queued"
        }
    }

    private var updated: String {
        guard let built = dashboard.snapshot?.generatedAt else { return "Never loaded" }
        return "Updated " + built.formatted(.relative(presentation: .named)) + (dashboard.isStale ? ", saved copy" : "")
    }
}

extension DashboardSource {
    /// Whether data arrives, in a few words. An importer is named; a source logged by hand has none.
    var status: String {
        let name = importer?.replacingOccurrences(of: "_", with: " ").capitalized
        return switch state {
        case "live": name.map { "\($0) connected" } ?? "Connected"
        case "waiting": name.map { "\($0) connected, no data yet" } ?? "No data yet"
        case "not_connected": name.map { "\($0) not connected" } ?? "Not connected"
        case "empty": "No source yet"
        default: state
        }
    }
}
