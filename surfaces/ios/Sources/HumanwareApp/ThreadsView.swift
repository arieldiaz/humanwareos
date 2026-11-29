import HumanwareKit
import SwiftUI

/// Open threads by status, then by channel. Tapping one opens it in Slack.
public struct ThreadsView: View {
    @Bindable var model: ThreadsModel
    @Environment(\.openURL) private var openURL

    public init(model: ThreadsModel) { self.model = model }

    public var body: some View {
        NavigationStack {
            List {
                if let snapshot = model.snapshot {
                    if model.isStale { StaleNotice(sampledAt: snapshot.sampledAt) }
                    ForEach(snapshot.groups, id: \.status) { group in
                        Section("\(group.label) · \(group.threads.count)") {
                            ForEach(group.channels, id: \.channel) { channel in
                                DisclosureGroup("#\(channel.channel) · \(channel.threads.count)") {
                                    ForEach(Array(channel.threads.enumerated()), id: \.offset) { _, thread in
                                        Button(thread.title) { openURL(thread.appURL) }.foregroundStyle(.primary)
                                    }
                                }
                            }
                        }
                    }
                } else if model.isLoading {
                    ProgressView()
                } else {
                    ContentUnavailableView("Threads unavailable", systemImage: "network.slash",
                                           description: Text("The thread list is on the private network. Turn it on and pull to refresh."))
                }
            }
            .navigationTitle("Threads")
            .refreshable { await model.load() }
            .task { await model.load() }
        }
    }
}

/// Says plainly that the list is a saved copy, and from when.
struct StaleNotice: View {
    let sampledAt: Date?

    var body: some View {
        Label {
            if let sampledAt { Text("Saved copy from \(sampledAt, format: .relative(presentation: .named)). Private network is off.") }
            else { Text("Saved copy. Private network is off.") }
        } icon: { Image(systemName: "clock.arrow.circlepath") }
        .font(.footnote).foregroundStyle(.secondary)
    }
}
