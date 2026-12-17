import Foundation
import Testing
@testable import HumanwareKit

@Suite struct ThreadFeedTests {
    static let feed = #"""
    {"ok":true,"sampledAt":"2026-11-06T16:03:12.345Z","extra":{"ignored":true},"groups":[
      {"status":"active","label":"Active","unknown":1,"threads":[
        {"channel":"beta","title":"Newest beta","appUrl":"slack://channel?id=B&message=3","extra":"x",
         "url":"https://example.slack.com/archives/B/p3","lastActivityAt":"2026-11-06T16:00:00Z"},
        {"channel":"Alpha","title":"Alpha one","appUrl":"slack://channel?id=A&message=2"},
        {"channel":"beta","title":"Older beta","appUrl":"slack://channel?id=B&message=1"},
        {"channel":"gamma","appUrl":"slack://channel?id=G"},
        {"channel":"gamma","title":"Bad url type","appUrl":42}
      ]},
      {"status":"act","label":"On you","threads":[
        {"channel":"delta","title":"Question","appUrl":"slack://channel?id=D"}
      ]},
      {"status":"waiting","label":"Waiting","threads":[
        {"channel":"delta","title":"Parked","appUrl":"slack://channel?id=D2"}
      ]},
      {"status":"scheduled","label":"Scheduled","threads":[
        {"channel":"alpha","title":"Later","appUrl":"slack://channel?id=A2"}
      ]},
      {"label":"No status","threads":[]},
      {"status":"closed","label":"Closed","threads":[
        {"channel":"beta","title":"Done","appUrl":"slack://channel?id=B2"},
        {"channel":"beta","title":"Done too","appUrl":"slack://channel?id=B3"}
      ]}
    ]}
    """#

    @Test func decodesGroupsAndCounts() throws {
        let snapshot = try ThreadSnapshot.decode(Data(Self.feed.utf8))
        #expect(snapshot.groups.map(\.status) == ["active", "act", "waiting", "scheduled", "closed"])
        #expect(snapshot.count == 8)
        // Parked groups (waiting, scheduled) and closed are not active.
        #expect(snapshot.activeCount == 4)

        let active = snapshot.groups[0]
        #expect(active.threads.count == 3)
        #expect(active.channels.map(\.channel) == ["Alpha", "beta"])
        #expect(active.channels[1].threads.map(\.title) == ["Newest beta", "Older beta"])
        #expect(active.threads[0].appURL == URL(string: "slack://channel?id=B&message=3"))
        #expect(active.threads[0].url == URL(string: "https://example.slack.com/archives/B/p3"))
        #expect(active.threads[0].lastActivityAt == Date(timeIntervalSince1970: 1_793_980_800))
        #expect(active.threads[1].url == nil && active.threads[1].lastActivityAt == nil)
    }

    @Test func parsesFractionalAndPlainDates() throws {
        let fractional = try ThreadSnapshot.decode(Data(Self.feed.utf8))
        #expect(fractional.sampledAt == Date(timeIntervalSince1970: 1_793_980_992.345))
        let plain = try ThreadSnapshot.decode(Data(#"{"ok":true,"sampledAt":"2026-11-06T16:03:12Z","groups":[]}"#.utf8))
        #expect(plain.sampledAt == Date(timeIntervalSince1970: 1_793_980_992))
        let missing = try ThreadSnapshot.decode(Data(#"{"ok":true}"#.utf8))
        #expect(missing.sampledAt == nil && missing.groups.isEmpty)
    }

    @Test func notOKThrows() {
        #expect(throws: ThreadFeedError.notOK) { try ThreadSnapshot.decode(Data(#"{"ok":false,"groups":[]}"#.utf8)) }
        #expect(throws: ThreadFeedError.notOK) { try ThreadSnapshot.decode(Data(#"{"groups":[]}"#.utf8)) }
        #expect(throws: (any Error).self) { try ThreadSnapshot.decode(Data("<html>".utf8)) }
    }

    @Test func clientSendsBearerAndChecksStatus() async throws {
        let seen = SeenRequests()
        let client = ThreadClient(endpoint: URL(string: "https://threads.example.com/threads")!, bearer: "token") { request in
            await seen.add(request)
            return (Data(Self.feed.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        #expect(try await client.fetch().count == 8)
        #expect(await seen.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer token")

        let failing = ThreadClient(endpoint: URL(string: "https://threads.example.com/threads")!) { request in
            (Data(), HTTPURLResponse(url: request.url!, statusCode: 502, httpVersion: nil, headerFields: nil)!)
        }
        await #expect(throws: ThreadFeedError.http(502)) { try await failing.fetch() }
    }
}

actor SeenRequests {
    private(set) var requests: [URLRequest] = []
    func add(_ request: URLRequest) { requests.append(request) }
}
