import Foundation
import HumanwareKit
import Observation
#if canImport(WidgetKit)
import WidgetKit
#endif

/// The dashboard feed for the home screen. It reads the private domain, which
/// needs the private network; when that is off, the last copy is shown with
/// its time. The app displays these numbers and computes none of them.
@MainActor @Observable
public final class DashboardModel {
    public private(set) var snapshot: DashboardSnapshot?
    /// True when `snapshot` is the cached copy because the feed could not be reached.
    public private(set) var isStale = false
    public private(set) var isLoading = false

    private let endpoint: URL
    private let cache: URL
    private let session: URLSession

    public init(endpoint: URL, cache: URL, session: URLSession = .shared) {
        self.endpoint = endpoint
        self.cache = cache
        self.session = session
        if let cached = DashboardSnapshot.cached(at: cache) {
            snapshot = cached
            isStale = true
        }
    }

    public func load() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            snapshot = try await DashboardSnapshot.fetch(from: endpoint, cache: cache, session: session)
            isStale = false
            // The feed changed, so the Today widget reads it again.
            #if canImport(WidgetKit)
            WidgetCenter.shared.reloadTimelines(ofKind: CaptureWidgetKind.today)
            #endif
        } catch {
            isStale = snapshot != nil
        }
    }
}
