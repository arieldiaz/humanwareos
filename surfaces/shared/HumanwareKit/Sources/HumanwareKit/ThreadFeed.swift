import Foundation

public struct ThreadItem: Sendable, Equatable {
    public let channel: String
    public let title: String
    /// Opens the thread in the Slack app.
    public let appURL: URL
    /// The thread's web address, when the feed supplies one.
    public let url: URL?
    public let lastActivityAt: Date?
}

public struct ThreadChannelGroup: Sendable, Equatable {
    public let channel: String
    public let threads: [ThreadItem]
}

public struct ThreadGroup: Sendable, Equatable {
    public let status: String
    public let label: String
    public let threads: [ThreadItem]

    /// Threads under alphabetical channel headings. The feed is newest first,
    /// and that recency order is kept inside each channel.
    public var channels: [ThreadChannelGroup] {
        let byChannel = Dictionary(grouping: threads, by: \.channel)
        return byChannel.keys
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            .map { ThreadChannelGroup(channel: $0, threads: byChannel[$0] ?? []) }
    }
}

public enum ThreadFeedError: Error, Sendable, Equatable {
    case notOK
    case http(Int)
}

/// The decoded `GET /threads` feed.
public struct ThreadSnapshot: Sendable, Equatable {
    public var groups: [ThreadGroup]
    public var sampledAt: Date?

    public init(groups: [ThreadGroup] = [], sampledAt: Date? = nil) {
        self.groups = groups
        self.sampledAt = sampledAt
    }

    public var count: Int { groups.reduce(0) { $0 + $1.threads.count } }
    /// Threads in every group except scheduled, waiting and closed.
    public var activeCount: Int {
        groups.filter { !["scheduled", "waiting", "closed"].contains($0.status) }.reduce(0) { $0 + $1.threads.count }
    }

    /// Decodes the feed, skipping malformed groups and threads. Throws when
    /// the feed does not say `"ok": true`.
    public static func decode(_ data: Data) throws -> ThreadSnapshot {
        let wire = try JSONDecoder().decode(Wire.self, from: data)
        guard wire.ok == true else { throw ThreadFeedError.notOK }
        let groups = (wire.groups ?? []).compactMap(\.value).map { group in
            ThreadGroup(status: group.status, label: group.label, threads: group.threads.compactMap { lossy in
                guard let thread = lossy.value, let url = URL(string: thread.appUrl) else { return nil }
                return ThreadItem(channel: thread.channel, title: thread.title, appURL: url,
                                  url: thread.url.flatMap(URL.init(string:)),
                                  lastActivityAt: thread.lastActivityAt.flatMap(parseDate))
            })
        }
        return ThreadSnapshot(groups: groups, sampledAt: wire.sampledAt.flatMap(parseDate))
    }

    static func parseDate(_ raw: String) -> Date? {
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw))
            ?? (try? Date.ISO8601FormatStyle().parse(raw))
    }

    private struct Wire: Decodable {
        var ok: Bool?
        var sampledAt: String?
        var groups: [Lossy<WireGroup>]?
    }

    private struct WireGroup: Decodable {
        var status: String
        var label: String
        var threads: [Lossy<WireThread>]
    }

    private struct WireThread: Decodable {
        var channel: String
        var title: String
        var appUrl: String
        var url: String?
        var lastActivityAt: String?
    }

    /// Decodes an element or nothing, so one bad element cannot sink the feed.
    private struct Lossy<Value: Decodable>: Decodable {
        var value: Value?
        init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
    }
}

/// Fetches the thread feed. `fetch` defaults to `URLSession.shared`.
public struct ThreadClient: Sendable {
    public typealias Fetch = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    public let endpoint: URL
    let bearer: String?
    let fetchData: Fetch

    public init(endpoint: URL, bearer: String? = nil,
                fetch: @escaping Fetch = { try await URLSession.shared.data(for: $0) }) {
        self.endpoint = endpoint
        self.bearer = bearer
        self.fetchData = fetch
    }

    public func fetch() async throws -> ThreadSnapshot {
        var request = URLRequest(url: endpoint, timeoutInterval: 8)
        request.httpMethod = "GET"
        if let bearer, !bearer.isEmpty { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await fetchData(request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(code) else { throw ThreadFeedError.http(code) }
        return try ThreadSnapshot.decode(data)
    }
}
