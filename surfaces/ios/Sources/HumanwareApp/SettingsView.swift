import HumanwareKit
import HumanwareShared
import SwiftUI

/// What the home screen does not need at a glance: whether this device can
/// send and what it could not, the recordings it keeps, its credential, and
/// where the dashboard's numbers come from.
struct SettingsView: View {
    @Bindable var center: CaptureCenter
    @Bindable var dashboard: DashboardModel
    let player: RecordingPlayer
    @State private var removing: QueuedCapture?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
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
                Section {
                    LabeledContent("Updated", value: updated)
                    Link("Open the full dashboard", destination: center.environment.configuration.dashboardPageURL)
                } header: {
                    Text("Dashboard")
                } footer: {
                    Text("The charts load on your private network. Off it, the last copy is shown with its time.")
                }
                Section("About") {
                    LabeledContent("Version", value: center.environment.configuration.clientLabel)
                }
            }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { dismiss() } }
            .task { await center.refresh() }
            .confirmationDialog("Remove this capture?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                                titleVisibility: .visible, presenting: removing) { item in
                Button("Remove", role: .destructive) { Task { await center.delete(.queued(item.id)) } }
                Button("Keep", role: .cancel) {}
            } message: { _ in
                Text("It was not accepted by your inbox. Removing deletes it from this device.")
            }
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
        return built.formatted(.relative(presentation: .named)) + (dashboard.isStale ? ", saved copy" : "")
    }
}
