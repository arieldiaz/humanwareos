import Foundation
import HumanwareKit
import Observation

/// The open-thread list. It reads the private domain, which needs the private
/// network; when that is off, the last snapshot is shown with its time.
@MainActor @Observable
public final class ThreadsModel {
    public private(set) var snapshot: ThreadSnapshot?
    /// True when `snapshot` came from the cache because the feed could not be reached.
    public private(set) var isStale = false
    public private(set) var isLoading = false

    private let endpoint: URL
    private let cache: URL
    private let session: URLSession

    public init(endpoint: URL, cache: URL, session: URLSession = .shared) {
        self.endpoint = endpoint
        self.cache = cache
        self.session = session
        if let data = try? Data(contentsOf: cache), let cached = try? ThreadSnapshot.decode(data) {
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
            snapshot = try ThreadSnapshot.decode(data)
            isStale = false
            try? data.write(to: cache, options: .atomic)
        } catch {
            isStale = snapshot != nil
        }
    }
}
