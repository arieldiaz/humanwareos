import Foundation
import Testing
@testable import HumanwareKit

/// Serialized, with the kill tests nested inside: while the kill tests spawn a
/// helper, the child briefly holds a reference to every file this process has
/// open, including a queue's drain lock, so a second drain microseconds after
/// the first could find the lock still held and report `.busy`. The app never
/// spawns processes; this only keeps the tests independent.
@Suite(.serialized) struct CaptureQueueTests {
    @Test func enqueueIsDurableWithPrivatePermissions() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let queue = makeQueue(dir, FakeTransport())
        let item = try await queue.enqueue(CaptureDraft(.file(Data("RIFF".utf8), fileName: "scan.pdf"), capturedAt: baseDate))

        #expect(item.capturedAt == "2026-10-26T16:03:12.345Z")
        #expect(item.sequenceKey == "001793030592345-" + item.id.uuidString.lowercased())
        #expect(dir.files() == [item.sequenceKey + ".json", item.sequenceKey + ".payload"])
        func mode(_ path: String) throws -> Int {
            try #require(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int)
        }
        #expect(try mode(dir.url.path) == 0o700)
        #expect(try mode(dir.url.appendingPathComponent(item.sequenceKey + ".json").path) == 0o600)
        #expect(try mode(dir.url.appendingPathComponent(item.sequenceKey + ".payload").path) == 0o600)
        let stored = try Data(contentsOf: dir.url.appendingPathComponent(item.sequenceKey + ".payload"))
        #expect(stored == Data("RIFF".utf8))
        #expect(try dir.url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }

    @Test func invalidDraftsAreRefused() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let queue = makeQueue(dir, FakeTransport())
        await #expect(throws: CaptureError.self) { try await queue.enqueue(CaptureDraft(.note("  \n"))) }
        await #expect(throws: CaptureError.self) { try await queue.enqueue(CaptureDraft(.link(URL(string: "file:///etc/hosts")!))) }
        await #expect(throws: CaptureError.self) { try await queue.enqueue(CaptureDraft(.file(Data(), fileName: "a.pdf"))) }
        #expect(try await queue.pending().isEmpty)
    }

    @Test func survivesRestartInOrder() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let first = makeQueue(dir, FakeTransport())
        try await first.enqueue(dictation("second", at: 5))
        try await first.enqueue(dictation("first", at: 1))

        let transport = FakeTransport()
        let restarted = makeQueue(dir, transport)
        #expect(try await restarted.pending().map(\.text) == ["first", "second"])
        let result = await restarted.drain()
        #expect(result == DrainResult(delivered: 2, rejected: 0, remaining: 0, stopped: .empty))
        #expect(await transport.texts() == ["first", "second"])
        #expect(try await restarted.pending().isEmpty)
        #expect(try await restarted.delivered().map(\.text) == ["first", "second"])
    }

    @Test func deliversOldestFirst() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let transport = FakeTransport()
        let queue = makeQueue(dir, transport)
        for (text, offset) in [("c", 3.0), ("a", 1.0), ("b", 2.0), ("d", 0.004)] {
            try await queue.enqueue(dictation(text, at: offset))
        }
        _ = await queue.drain()
        #expect(await transport.texts() == ["d", "a", "b", "c"])
    }

    @Test func transientFailureBlocksTheHead() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let transport = FakeTransport([.http(500, "", contentType: "text/plain")])
        let queue = makeQueue(dir, transport)
        try await queue.enqueue(dictation("a", at: 0))
        try await queue.enqueue(dictation("b", at: 1))

        let result = await queue.drain()
        #expect(result == DrainResult(delivered: 0, rejected: 0, remaining: 2, stopped: .transient("HTTP 500")))
        #expect(await transport.texts() == ["a"])
        let head = try #require(try await queue.pending().first)
        #expect(head.attempts == 1 && head.lastError == "HTTP 500" && head.text == "a")

        #expect(await queue.drain().delivered == 2)
        #expect(await transport.texts() == ["a", "a", "b"])
    }

    @Test func rejectedItemDoesNotBlockAndCanBeDiscarded() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let transport = FakeTransport([.http(415, #"{"error":"unsupportedType","message":"Not a photo"}"#)])
        let queue = makeQueue(dir, transport)
        let bad = try await queue.enqueue(CaptureDraft(.file(Data("??".utf8), fileName: "x.bin"), capturedAt: baseDate))
        let after = try await queue.enqueue(dictation("after", at: 1))

        #expect(await queue.drain() == DrainResult(delivered: 1, rejected: 1, remaining: 0, stopped: .empty))
        let rejected = try await queue.rejected()
        #expect(rejected.map(\.id) == [bad.id])
        #expect(rejected.first?.state == .rejected(reason: "unsupportedType", message: "Not a photo"))
        #expect(dir.files() == [bad.sequenceKey + ".json", bad.sequenceKey + ".payload", after.sequenceKey + ".json"])

        // A later drain leaves it alone.
        #expect(await queue.drain() == DrainResult(delivered: 0, rejected: 0, remaining: 0, stopped: .empty))
        try await queue.discard(bad.id)
        #expect(try await queue.rejected().isEmpty)
        #expect(dir.files() == [after.sequenceKey + ".json"])
        await #expect(throws: CaptureError.notFound(bad.id)) { try await queue.discard(bad.id) }
    }

    @Test func acceptedButLostIsResentIdenticallyAndRemovedOnDuplicate() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let transport = FakeTransport([.acceptedThenLost, .http(200, duplicateBody)])
        let bytes = Data((0..<2048).map { UInt8($0 % 251) })
        let draft = CaptureDraft(.file(bytes, fileName: "Résumé \"final\".pdf"), note: "for review", context: "works",
                                 location: CaptureLocation(latitude: 1.5, longitude: 2.25, city: "Example City"),
                                 capturedAt: baseDate)
        try await makeQueue(dir, transport).enqueue(draft)
        let first = await makeQueue(dir, transport).drain()
        #expect(first.stopped == .transient(URLError(.networkConnectionLost).localizedDescription))
        #expect(first.remaining == 1)

        // Restart with a renamed device and a new app version: the record's frozen values still win.
        let restarted = makeQueue(dir, transport, device: CaptureDevice(name: "Renamed Phone", model: "iPad"),
                                  clientLabel: "ios/2.0 (40)")
        #expect(await restarted.drain() == DrainResult(delivered: 1, rejected: 0, remaining: 0, stopped: .empty))
        #expect(try await restarted.delivered().map(\.state) == [.delivered(at: baseDate, captureId: "cap-1")])

        let forms = await transport.forms()
        try #require(forms.count == 2)
        #expect(forms[0].boundary != forms[1].boundary)
        #expect(forms[0].parts == forms[1].parts)
        #expect(forms[1].field("deviceName") == "Test iPhone")
        #expect(forms[1].field("deviceModel") == "iPhone")
        #expect(forms[1].field("client") == "ios/1.0 (12)")
        #expect(forms[1].field("capturedAt") == "2026-10-26T16:03:12.345Z")
        #expect(forms[1].file("file")?.data == bytes)
        #expect(forms[1].file("file")?.fileName == "Résumé \"final\".pdf")
        #expect(forms[1].field("note") == "for review")
        #expect(forms[1].field("context") == "works")
        #expect(forms[1].field("latitude") == "1.5" && forms[1].field("locationCity") == "Example City")
    }

    @Test func retriesSendIdenticalBodies() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let transport = FakeTransport([.http(503, #"{"error":"unavailable"}"#), .failure(.timedOut), .http(429, "")])
        let queue = makeQueue(dir, transport)
        try await adoptAudio(Data("audio-bytes".utf8), into: queue, dir: dir)
        for _ in 0..<4 { _ = await queue.drain() }
        let forms = await transport.forms()
        #expect(forms.count == 4)
        #expect(Set(forms.map(\.boundary)).count == 4)
        #expect(forms.allSatisfy { $0.parts == forms[0].parts })
        #expect(forms[0].file("audio")?.data == Data("audio-bytes".utf8))
        #expect(forms[0].file("audio")?.fileName == "Capture.m4a")
        #expect(try await queue.pending().isEmpty)
    }

    @Test func unauthorizedStopsWithoutBurningAttempts() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let transport = FakeTransport([.http(401, ""), .http(302, "")])
        let queue = makeQueue(dir, transport)
        try await queue.enqueue(dictation("a", at: 0))
        try await queue.enqueue(dictation("b", at: 1))
        #expect(await queue.drain() == DrainResult(delivered: 0, rejected: 0, remaining: 2, stopped: .unauthorized))
        #expect(await queue.drain().stopped == .unauthorized)
        #expect(try await queue.pending().map(\.attempts) == [0, 0])
        #expect(await transport.texts() == ["a", "a"])

        let unenrolled = makeQueue(dir, transport, credentials: NotEnrolled())
        #expect(await unenrolled.drain() == DrainResult(delivered: 0, rejected: 0, remaining: 2, stopped: .unauthorized))
        #expect(await transport.requests.count == 2)
        #expect(try await unenrolled.pending().map(\.attempts) == [0, 0])
    }

    @Test func secondDrainerIsBusy() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let entered = Gate(), release = Gate()
        let transport = FakeTransport()
        await transport.setHook { _ in
            await entered.open()
            await release.wait()
        }
        let one = makeQueue(dir, transport), two = makeQueue(dir, transport)
        try await one.enqueue(dictation("a"))

        async let firstPass = one.drain()
        await entered.wait()
        #expect(await two.drain() == DrainResult(delivered: 0, rejected: 0, remaining: 1, stopped: .busy))
        #expect(await one.drain().stopped == .busy) // the same instance is also refused while draining
        await release.open()
        #expect(await firstPass == DrainResult(delivered: 1, rejected: 0, remaining: 0, stopped: .empty))
        #expect(await transport.requests.count == 1)
        #expect(await two.drain().stopped == .empty) // the lock is released afterwards
    }

    @Test func itemEnqueuedMidDrainGoesOutInTheSamePass() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let transport = FakeTransport()
        let drainer = makeQueue(dir, transport), extensionQueue = makeQueue(dir, transport)
        await transport.setHook { number in
            if number == 1 { _ = try? await extensionQueue.enqueue(dictation("from extension", at: 10)) }
        }
        try await drainer.enqueue(dictation("from app", at: 0))
        #expect(await drainer.drain() == DrainResult(delivered: 2, rejected: 0, remaining: 0, stopped: .empty))
        #expect(await transport.texts() == ["from app", "from extension"])
    }

    @Test func runBacksOffThenStopsWhenEmpty() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let sleeps = SleepLog()
        let transport = FakeTransport([.http(500, ""), .failure(.notConnectedToInternet)])
        let queue = makeQueue(dir, transport, sleeps: sleeps)
        try await queue.enqueue(dictation("a", at: 0))
        try await queue.enqueue(dictation("b", at: 1))
        await queue.run()

        let delays = await sleeps.delays
        #expect(delays.count == 2)
        #expect((1.6...2.4).contains(delays[0]))
        #expect((3.2...4.8).contains(delays[1]))
        #expect(await transport.texts() == ["a", "a", "a", "b"])
        #expect(try await queue.pending().isEmpty)
    }

    @Test func runStopsOnUnauthorizedAndCancellation() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let sleeps = SleepLog()
        let queue = makeQueue(dir, FakeTransport([.http(403, "<html>", contentType: "text/html")]), sleeps: sleeps)
        try await queue.enqueue(dictation("a"))
        await queue.run()
        #expect(await sleeps.delays.isEmpty)

        let cancelled = CaptureQueue(
            directory: dir.url,
            client: CaptureClient(endpoint: testEndpoint, credentials: StaticCredentials(testHeaders),
                                  transport: FakeTransport(Array(repeating: .http(500, ""), count: 100))),
            device: testDevice, clientLabel: "test",
            sleep: { _ in throw CancellationError() })
        await cancelled.run() // returns because the sleeper reports cancellation
        #expect(try await cancelled.pending().first?.attempts == 1)
    }

    @Test func corruptRecordIsSkippedAndKept() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let transport = FakeTransport()
        let queue = makeQueue(dir, transport)
        try await queue.enqueue(dictation("good", at: 1))
        let corrupt = "000000000000001-corrupt.json"
        try Data("{not json".utf8).write(to: dir.url.appendingPathComponent(corrupt))

        #expect(try await queue.pending().map(\.text) == ["good"])
        #expect(await queue.drain() == DrainResult(delivered: 1, rejected: 0, remaining: 0, stopped: .empty))
        #expect(dir.files().contains(corrupt))
    }

    @Test func sweepNeverRemovesTheOnlyCopyOfAPayload() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let queue = makeQueue(dir, FakeTransport([.http(500, "")]))
        let kept = try await queue.enqueue(CaptureDraft(.file(Data("a".utf8), fileName: "a.pdf"), capturedAt: baseDate))
        func age(_ name: String, _ seconds: TimeInterval) throws {
            try FileManager.default.setAttributes([.modificationDate: baseDate.addingTimeInterval(-seconds)],
                                                  ofItemAtPath: dir.url.appendingPathComponent(name).path)
        }
        func write(_ name: String, age seconds: TimeInterval) throws {
            try Data("x".utf8).write(to: dir.url.appendingPathComponent(name))
            try age(name, seconds)
        }
        try write("000000000000001-sole.payload", age: 7200)
        try write(".tmp-abandoned", age: 7200)
        try write(".tmp-fresh", age: 600)
        // The link an adoption left before it could commit: the recording still has the file.
        let recording = dir.url.deletingLastPathComponent().appendingPathComponent("recording.m4a")
        try Data("audio".utf8).write(to: recording)
        #expect(link(recording.path, dir.url.appendingPathComponent("000000000000002-linked.payload").path) == 0)
        try age("000000000000002-linked.payload", 7200)
        try age(kept.sequenceKey + ".payload", 7200)

        _ = await queue.drain()
        #expect(dir.files() == [".tmp-fresh", "000000000000001-sole.payload", kept.sequenceKey + ".json", kept.sequenceKey + ".payload"])
        #expect(try Data(contentsOf: recording) == Data("audio".utf8))
    }

    @Test func deliveredOriginalIsKeptForTheBackupWindowThenRemoved() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let queue = makeQueue(dir, FakeTransport())
        let item = try await adoptAudio(Data("audio".utf8), into: queue, dir: dir)
        #expect(await queue.drain().delivered == 1)
        #expect(dir.files() == [item.sequenceKey + ".json", item.sequenceKey + ".payload"])

        _ = await makeQueue(dir, FakeTransport(), now: baseDate.addingTimeInterval(CaptureQueue.retention - 60)).drain()
        #expect(dir.files() == [item.sequenceKey + ".json", item.sequenceKey + ".payload"])
        _ = await makeQueue(dir, FakeTransport(), now: baseDate.addingTimeInterval(CaptureQueue.retention + 60)).drain()
        #expect(dir.files().isEmpty)
    }

    @Test func undeliveredOriginalsAreNeverRemovedAutomatically() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let transport = FakeTransport([.http(413, #"{"error":"tooLarge","message":"Too big"}"#), .http(503, "")])
        let rejected = try await adoptAudio(Data("first".utf8), into: makeQueue(dir, transport), dir: dir)
        let waiting = try await adoptAudio(Data("second".utf8), into: makeQueue(dir, transport), dir: dir, at: 1)
        let years = makeQueue(dir, transport, now: baseDate.addingTimeInterval(10 * 365 * 24 * 3600))
        #expect(await years.drain() == DrainResult(delivered: 0, rejected: 1, remaining: 1, stopped: .transient("HTTP 503")))
        #expect(dir.files() == [rejected.sequenceKey + ".json", rejected.sequenceKey + ".payload",
                                waiting.sequenceKey + ".json", waiting.sequenceKey + ".payload"])
    }

    @Test func retryPutsARejectedItemBackInLine() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let transport = FakeTransport([.http(413, #"{"error":"tooLarge"}"#)])
        let queue = makeQueue(dir, transport)
        let item = try await adoptAudio(Data("audio".utf8), into: queue, dir: dir)
        #expect(await queue.drain().rejected == 1)
        try await queue.retry(item.id)
        #expect(try await queue.pending().map(\.id) == [item.id])
        #expect(await queue.drain().delivered == 1)
        let forms = await transport.forms()
        #expect(forms.count == 2 && forms[0].parts == forms[1].parts)
        await #expect(throws: CaptureError.notFound(UUID(uuidString: "00000000-0000-0000-0000-000000000000")!)) {
            try await queue.retry(UUID(uuidString: "00000000-0000-0000-0000-000000000000")!)
        }
    }

    @Test func adoptionLinksTheFileAndKeepsTheRecordingIdentity() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let transport = FakeTransport()
        // The queue's own device is not the recording's: the recording's identity wins.
        let queue = makeQueue(dir, transport, device: CaptureDevice(name: "Other", model: "iPad"), clientLabel: "ios/9 (9)")
        let identity = CaptureIdentity(capturedAt: baseDate, device: testDevice, client: "watchos/1.0 (3)", context: "life")
        let media = dir.url.deletingLastPathComponent().appendingPathComponent("\(identity.sequenceKey).m4a")
        try FileManager.default.createDirectory(at: dir.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("m4a-bytes".utf8).write(to: media)
        let summary = RecordingSummary(duration: 61.5, interruption: "The app stopped while recording.")
        let item = try await queue.adopt(identity, media: media, recording: summary, location: CaptureLocation(latitude: 1, longitude: 2))
        #expect(try await queue.adopt(identity, media: media, recording: summary, location: nil) == item)
        #expect(item.id == identity.id && item.sequenceKey == identity.sequenceKey && item.recording == summary)

        func inode(_ url: URL) throws -> Int? { try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int }
        let payload = try #require(queue.payloadURL(item))
        #expect(try inode(payload) == inode(media))
        #expect(await queue.holds(sequenceKey: identity.sequenceKey))

        #expect(await queue.drain().delivered == 1)
        let form = try #require(await transport.forms().first)
        #expect(form.field("capturedAt") == "2026-10-26T16:03:12.345Z")
        #expect(form.field("deviceName") == "Test iPhone" && form.field("client") == "watchos/1.0 (3)")
        #expect(form.field("context") == "life" && form.field("latitude") == "1.0")
        #expect(form.file("audio")?.data == Data("m4a-bytes".utf8))
    }

    @Test func missingPayloadIsRejectedNotBlocking() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let transport = FakeTransport()
        let queue = makeQueue(dir, transport)
        let item = try await queue.enqueue(CaptureDraft(.file(Data("x".utf8), fileName: "a.png"), capturedAt: baseDate))
        try await queue.enqueue(dictation("next", at: 1))
        try FileManager.default.removeItem(at: dir.url.appendingPathComponent(item.sequenceKey + ".payload"))

        #expect(await queue.drain() == DrainResult(delivered: 1, rejected: 1, remaining: 0, stopped: .empty))
        #expect(try await queue.rejected().first?.state == .rejected(reason: "payloadMissing", message: "The file for this capture is missing."))
    }
}
