import Foundation
import HumanwareKit
import Observation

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
        if let data = try? Data(contentsOf: cache), let cached = try? DashboardSnapshot.decode(data) {
            snapshot = cached
            isStale = true
        }
    }

    public func load() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        var request = URLRequest(url: endpoint, timeoutInterval: 8)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            snapshot = try DashboardSnapshot.decode(data)
            isStale = false
            try? data.write(to: cache, options: .atomic)
        } catch {
            isStale = snapshot != nil
        }
    }
}
