import HumanwareKit
import SwiftUI
import WebKit

/// Helm: a native glance of open threads by status, then the private domain's
/// own pages in a web view. Nothing here is authoritative, it only displays.
public struct HelmView: View {
    @Bindable var threads: ThreadsModel
    let page: URL

    public init(threads: ThreadsModel, page: URL) {
        self.threads = threads
        self.page = page
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let snapshot = threads.snapshot {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(snapshot.groups, id: \.status) { group in
                                VStack(alignment: .leading) {
                                    Text("\(group.threads.count)").font(.title2.bold()).monospacedDigit()
                                    Text(group.label).font(.caption).foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 14).padding(.vertical, 10)
                                .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
                            }
                        }.padding()
                    }
                    if threads.isStale { StaleNotice(sampledAt: snapshot.sampledAt).padding(.horizontal) }
                }
                PrivatePage(url: page)
            }
            .navigationTitle("Helm")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .task { await threads.load() }
        }
    }
}

/// Says plainly that what is shown is a saved copy, and from when.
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

/// A web view confined to the private domain: a link to any other host opens
/// in the system browser, so the app never becomes a general browser.
@MainActor
struct PrivatePage {
    let url: URL

    func makeWebView(context: Context) -> WKWebView {
        let view = WKWebView(frame: .zero)
        view.navigationDelegate = context.coordinator
        view.load(URLRequest(url: url))
        return view
    }

    func makeCoordinator() -> Coordinator { Coordinator(host: url.host()) }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        let host: String?
        init(host: String?) { self.host = host }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let target = action.request.url, action.targetFrame?.isMainFrame != false else { return .allow }
            if target.host() == host || target.scheme == "about" { return .allow }
            PrivatePage.openExternally(target)
            return .cancel
        }
    }
}

#if os(iOS)
extension PrivatePage: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { makeWebView(context: context) }
    func updateUIView(_ view: WKWebView, context: Context) {}
    static func openExternally(_ url: URL) { UIApplication.shared.open(url) }
}
#else
extension PrivatePage: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { makeWebView(context: context) }
    func updateNSView(_ view: WKWebView, context: Context) {}
    static func openExternally(_ url: URL) { NSWorkspace.shared.open(url) }
}
#endif
