import Foundation
import Testing
@testable import HumanwareKit

/// Serialized, with the kill tests nested inside: while the kill tests spawn a
/// helper, the child briefly holds a reference to every file this process has
/// open, including a queue's lock, which would only delay these tests. The app
/// never spawns processes; this only keeps the timing independent.
@Suite(.serialized) struct CaptureQueueTests {
    @Test func repeatedNoteHandoffKeepsOneRecord() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let id = UUID()
        let draft = CaptureDraft(.note("One note"), capturedAt: baseDate)
        let first = try await makeQueue(dir).enqueue(draft, id: id)
        let reopened = makeQueue(dir)
        let retried = try await reopened.enqueue(draft, id: id)
        #expect(first.sequenceKey == retried.sequenceKey)
        #expect(try await reopened.pending().count == 1)
    }

    @Test func enqueueIsDurableWithPrivatePermissions() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let queue = makeQueue(dir)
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
        let queue = makeQueue(dir)
        await #expect(throws: CaptureError.self) { try await queue.enqueue(CaptureDraft(.note("  \n"))) }
        await #expect(throws: CaptureError.self) { try await queue.enqueue(CaptureDraft(.link(URL(string: "file:///etc/hosts")!))) }
        await #expect(throws: CaptureError.self) { try await queue.enqueue(CaptureDraft(.file(Data(), fileName: "a.pdf"))) }
        #expect(try await queue.pending().isEmpty)
    }

    @Test func survivesRestartInOrder() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let first = makeQueue(dir)
        try await first.enqueue(dictation("second", at: 5))
        try await first.enqueue(dictation("first", at: 1))

        let uploads = FakeUploads()
        let restarted = makeQueue(dir)
        #expect(try await restarted.pending().map(\.text) == ["first", "second"])
        #expect(await deliverAll(restarted, uploads).delivered == 2)
        #expect(uploads.texts() == ["first", "second"])
        #expect(try await restarted.pending().isEmpty)
        #expect(try await restarted.delivered().map(\.text) == ["first", "second"])
        #expect(dir.bodies().isEmpty)
    }

    @Test func handsOverOldestFirstUpToTheLimit() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads()
        let queue = makeQueue(dir)
        for (text, offset) in [("c", 3.0), ("a", 1.0), ("b", 2.0), ("d", 0.004), ("e", 4)] {
            try await queue.enqueue(dictation(text, at: offset))
        }
        let result = await queue.dispatch(uploads.session())
        #expect(result == DispatchResult(started: 4, uploading: 4, pending: 5, unauthorized: false))
        #expect(uploads.texts() == ["d", "a", "b", "c"])
        #expect(dir.bodies().count == 4)
        // Nothing is handed over twice while its upload is out.
        #expect(await queue.dispatch(uploads.session()).started == 0)
        await deliverAll(queue, uploads)
        #expect(uploads.texts() == ["d", "a", "b", "c", "e"])
    }

    @Test func aLargeRecordingDoesNotHoldBackANote() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads()
        let queue = makeQueue(dir)
        let recording = try await adoptAudio(Data(repeating: 7, count: 1 << 20), into: queue, dir: dir)
        try await queue.enqueue(dictation("after", at: 1))
        let session = uploads.session()
        await queue.dispatch(session)
        // The note finishes while the recording is still uploading.
        let note = try #require(uploads.open().last)
        await queue.complete(try #require(await uploads.finish(note.task)), session: session)
        #expect(try await queue.delivered().map(\.text) == ["after"])
        #expect(try await queue.pending().map(\.id) == [recording.id])
    }

    @Test func transientFailureRetriesThatItemAloneAfterABackoff() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads([.http(500, "", contentType: "text/plain")])
        let queue = makeQueue(dir)
        try await queue.enqueue(dictation("a", at: 0))
        try await queue.enqueue(dictation("b", at: 1))
        let session = uploads.session()
        await queue.dispatch(session)

        let outcome = await queue.complete(try #require(await uploads.finish(1)), session: session)
        #expect(outcome == .retry("HTTP 500"))
        let head = try #require(try await queue.pending().first)
        #expect(head.attempts == 1 && head.lastError == "HTTP 500" && head.text == "a")
        // Sent again by the system after the backoff, with no process awake.
        #expect(head.upload?.notBefore == baseDate.addingTimeInterval(2))
        #expect(uploads.open().map(\.task) == [2, 3] && uploads.open().last?.notBefore == baseDate.addingTimeInterval(2))
        #expect(await queue.complete(try #require(await uploads.finish(2)), session: session) == .delivered(captureId: "cap-1", duplicate: false, message: "Sent ✓"))
        #expect(await queue.complete(try #require(await uploads.finish(3)), session: session) != nil)
        #expect(uploads.texts() == ["a", "b", "a"])
        #expect(try await queue.pending().isEmpty && dir.bodies().isEmpty)
    }

    @Test func backoffGrowsAndTheOwnerCanSkipIt() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads([.http(503, #"{"error":"unavailable"}"#), .failure(.notConnectedToInternet)])
        let queue = makeQueue(dir)
        try await queue.enqueue(dictation("a"))
        let session = uploads.session()
        await queue.dispatch(session)
        await queue.complete(try #require(await uploads.finish(1)), session: session)
        await queue.complete(try #require(await uploads.finish(2)), session: session)
        #expect(uploads.uploads.map(\.notBefore) == [nil, baseDate.addingTimeInterval(2), baseDate.addingTimeInterval(4)])
        #expect(try await queue.pending().first?.lastError == URLError(.notConnectedToInternet).localizedDescription)

        // The network came back with the app open: the waiting retry goes now.
        #expect(await queue.dispatch(session, now: true).started == 1)
        #expect(uploads.cancelled == [3])
        #expect(uploads.uploads.last?.notBefore == nil)
        await uploads.attach { completion in await queue.complete(completion, session: session) }
        await uploads.flush() // the cancelled task's report changes nothing
        #expect(try await queue.pending().first?.upload?.task == 4)
        #expect(dir.bodies().count == 1)
        await uploads.finish(4)
        #expect(try await queue.delivered().count == 1 && dir.bodies().isEmpty)
    }

    @Test func rejectedItemDoesNotBlockAndCanBeDiscarded() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads([.http(415, #"{"error":"unsupportedType","message":"Not a photo"}"#)])
        let queue = makeQueue(dir)
        let bad = try await queue.enqueue(CaptureDraft(.file(Data("??".utf8), fileName: "x.bin"), capturedAt: baseDate))
        let after = try await queue.enqueue(dictation("after", at: 1))

        let outcomes = await deliverAll(queue, uploads)
        #expect(outcomes == [.rejected(reason: "unsupportedType", message: "Not a photo"), .delivered(captureId: "cap-1", duplicate: false, message: "Sent ✓")])
        let rejected = try await queue.rejected()
        #expect(rejected.map(\.id) == [bad.id])
        #expect(rejected.first?.state == .rejected(reason: "unsupportedType", message: "Not a photo"))
        #expect(dir.files() == [bad.sequenceKey + ".json", bad.sequenceKey + ".payload", after.sequenceKey + ".json"])
        #expect(dir.bodies().isEmpty)

        // A later pass leaves it alone.
        #expect(await deliverAll(queue, uploads).isEmpty)
        try await queue.discard(bad.id)
        #expect(try await queue.rejected().isEmpty)
        #expect(dir.files() == [after.sequenceKey + ".json"])
        await #expect(throws: CaptureError.notFound(bad.id)) { try await queue.discard(bad.id) }
    }

    @Test func acceptedButLostIsResentIdenticallyAndRemovedOnDuplicate() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads([.acceptedThenLost, .http(200, duplicateBody)])
        let bytes = Data((0..<2048).map { UInt8($0 % 251) })
        let draft = CaptureDraft(.file(bytes, fileName: "Résumé \"final\".pdf"), note: "for review", context: "works",
                                 location: CaptureLocation(latitude: 1.5, longitude: 2.25, city: "Example City"),
                                 capturedAt: baseDate)
        let session = uploads.session()
        let first = makeQueue(dir)
        try await first.enqueue(draft)
        await first.dispatch(session)
        #expect(await first.complete(try #require(await uploads.finish(1)), session: session)
                == .retry(URLError(.networkConnectionLost).localizedDescription))
        #expect(try await first.pending().count == 1)

        // Restart with a renamed device and a new app version: the record's frozen values still win.
        let restarted = makeQueue(dir, device: CaptureDevice(name: "Renamed Phone", model: "iPad"), clientLabel: "ios/2.0 (40)")
        await restarted.reconcile(session)
        #expect(await restarted.complete(try #require(await uploads.finish(2)), session: session)
                == .delivered(captureId: "cap-1", duplicate: true, message: "Already sent ✓"))
        #expect(try await restarted.delivered().map(\.state) == [.delivered(at: baseDate, captureId: "cap-1")])

        let forms = uploads.forms()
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
        #expect(dir.bodies().isEmpty)
    }

    @Test func retriesSendIdenticalBodies() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads([.http(503, #"{"error":"unavailable"}"#), .failure(.timedOut), .http(429, "")])
        let queue = makeQueue(dir)
        try await adoptAudio(Data("audio-bytes".utf8), into: queue, dir: dir)
        #expect(await deliverAll(queue, uploads).delivered == 1)
        let forms = uploads.forms()
        #expect(forms.count == 4)
        #expect(Set(forms.map(\.boundary)).count == 4)
        #expect(forms.allSatisfy { $0.parts == forms[0].parts })
        #expect(forms[0].file("audio")?.data == Data("audio-bytes".utf8))
        #expect(forms[0].file("audio")?.fileName == "Capture.m4a")
        #expect(try await queue.pending().isEmpty)
        // Each upload read its own body file, in the queue's directory, never the temporary directory.
        #expect(uploads.uploads.allSatisfy { $0.bodyFile.deletingLastPathComponent().standardizedFileURL
            == dir.url.appendingPathComponent("uploads").standardizedFileURL })
        #expect(Set(uploads.uploads.map(\.bodyFile)).count == 4)
    }

    @Test func unauthorizedPausesWithoutBurningAttemptsUntilTheOwnerIsBack() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads([.http(401, ""), .http(302, "", contentType: "text/plain")])
        let queue = makeQueue(dir)
        try await queue.enqueue(dictation("a", at: 0))
        try await queue.enqueue(dictation("b", at: 1))
        let session = uploads.session()
        await queue.dispatch(session)
        #expect(await queue.complete(try #require(await uploads.finish(1)), session: session) == .unauthorized)
        #expect(await queue.complete(try #require(await uploads.finish(2)), session: session) == .unauthorized)
        #expect(try await queue.pending().map(\.attempts) == [0, 0])
        #expect(try await queue.pending().allSatisfy { $0.upload == nil } && dir.bodies().isEmpty)

        // In the background nothing more is tried; the owner opening the app tries again.
        #expect(await queue.dispatch(session) == DispatchResult(started: 0, uploading: 0, pending: 2, unauthorized: true))
        #expect(await queue.dispatch(session, now: true) == DispatchResult(started: 2, uploading: 2, pending: 2, unauthorized: false))
        #expect(await deliverAll(queue, uploads).delivered == 2)
        #expect(uploads.texts() == ["a", "b", "a", "b"])

        let unenrolled = makeQueue(dir, credentials: NotEnrolled())
        try await unenrolled.enqueue(dictation("c", at: 2))
        #expect(await unenrolled.dispatch(session, now: true) == DispatchResult(started: 0, uploading: 0, pending: 1, unauthorized: true))
        #expect(uploads.uploads.count == 4)
        #expect(try await unenrolled.pending().map(\.attempts) == [0])
    }

    @Test func anItemIsNeverInTwoUploadsAtOnceAcrossProcesses() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads()
        // The app and its share extension: two processes, two sessions, one directory.
        let app = makeQueue(dir), share = makeQueue(dir)
        for index in 0..<12 { try await app.enqueue(dictation("n\(index)", at: Double(index))) }
        await withTaskGroup(of: Void.self) { group in
            for round in 0..<20 {
                group.addTask { await (round.isMultiple(of: 2) ? app : share).dispatch(uploads.session(round.isMultiple(of: 2) ? "app" : "share")) }
            }
        }
        let labels = uploads.uploads.map(\.label)
        #expect(labels.count == CaptureQueue.maximumUploads && Set(labels).count == labels.count)
        // Each process finishes its own; the slots refill without a second upload of anything.
        while let next = (uploads.open("app") + uploads.open("share")).first {
            let session = uploads.session(next.session)
            let queue = next.session == "app" ? app : share
            await queue.complete(try #require(await uploads.finish(next.task)), session: session)
            await queue.dispatch(session)
        }
        #expect(uploads.uploads.count == 12 && Set(uploads.uploads.map(\.label)).count == 12)
        #expect(try await app.delivered().count == 12)
    }

    @Test func anItemFromTheShareExtensionGoesOutWithTheNextRefill() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads()
        let app = makeQueue(dir), extensionQueue = makeQueue(dir)
        let delivery = CaptureDelivery(queue: app, session: uploads.session())
        await uploads.attach { await delivery.handle($0) }
        try await app.enqueue(dictation("from app", at: 0))
        await delivery.start()
        try await extensionQueue.enqueue(dictation("from extension", at: 10))
        await uploads.finish(1)
        #expect(uploads.open().map(\.label) == [try #require(try await app.pending().first?.sequenceKey)])
        await uploads.finish(2)
        #expect(uploads.texts() == ["from app", "from extension"])
    }

    @Test func corruptRecordIsSkippedAndKept() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads()
        let queue = makeQueue(dir)
        try await queue.enqueue(dictation("good", at: 1))
        let corrupt = "000000000000001-corrupt.json"
        try Data("{not json".utf8).write(to: dir.url.appendingPathComponent(corrupt))

        #expect(try await queue.pending().map(\.text) == ["good"])
        #expect(await deliverAll(queue, uploads).delivered == 1)
        #expect(dir.files().contains(corrupt))
    }

    @Test func sweepNeverRemovesTheOnlyCopyOfAPayload() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let queue = makeQueue(dir)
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

        await queue.dispatch(FakeUploads().session())
        #expect(dir.files() == [".tmp-fresh", "000000000000001-sole.payload", kept.sequenceKey + ".json", kept.sequenceKey + ".payload"])
        #expect(try Data(contentsOf: recording) == Data("audio".utf8))
    }

    @Test func deliveredOriginalIsKeptForTheBackupWindowThenRemoved() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let queue = makeQueue(dir)
        let item = try await adoptAudio(Data("audio".utf8), into: queue, dir: dir)
        #expect(await deliverAll(queue, FakeUploads()).delivered == 1)
        #expect(dir.files() == [item.sequenceKey + ".json", item.sequenceKey + ".payload"])

        await makeQueue(dir, now: baseDate.addingTimeInterval(CaptureQueue.retention - 60)).dispatch(FakeUploads().session())
        #expect(dir.files() == [item.sequenceKey + ".json", item.sequenceKey + ".payload"])
        await makeQueue(dir, now: baseDate.addingTimeInterval(CaptureQueue.retention + 60)).dispatch(FakeUploads().session())
        #expect(dir.files().isEmpty)
    }

    @Test func undeliveredOriginalsAreNeverRemovedAutomatically() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads([.http(413, #"{"error":"tooLarge","message":"Too big"}"#), .http(503, "")])
        let rejected = try await adoptAudio(Data("first".utf8), into: makeQueue(dir), dir: dir)
        let waiting = try await adoptAudio(Data("second".utf8), into: makeQueue(dir), dir: dir, at: 1)
        let years = makeQueue(dir, now: baseDate.addingTimeInterval(10 * 365 * 24 * 3600))
        #expect(await deliverAll(years, uploads, limit: 2) == [.rejected(reason: "tooLarge", message: "Too big"), .retry("HTTP 503")])
        #expect(dir.files() == [rejected.sequenceKey + ".json", rejected.sequenceKey + ".payload",
                                waiting.sequenceKey + ".json", waiting.sequenceKey + ".payload"])
    }

    @Test func retryPutsARejectedItemBackInLine() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads([.http(413, #"{"error":"tooLarge"}"#)])
        let queue = makeQueue(dir)
        let item = try await adoptAudio(Data("audio".utf8), into: queue, dir: dir)
        #expect(await deliverAll(queue, uploads) == [.rejected(reason: "tooLarge", message: nil)])
        try await queue.retry(item.id)
        #expect(try await queue.pending().map(\.id) == [item.id])
        #expect(await deliverAll(queue, uploads).delivered == 1)
        let forms = uploads.forms()
        #expect(forms.count == 2 && forms[0].parts == forms[1].parts)
        await #expect(throws: CaptureError.notFound(UUID(uuidString: "00000000-0000-0000-0000-000000000000")!)) {
            try await queue.retry(UUID(uuidString: "00000000-0000-0000-0000-000000000000")!)
        }
    }

    @Test func adoptionLinksTheFileAndKeepsTheRecordingIdentity() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads()
        // The queue's own device is not the recording's: the recording's identity wins.
        let queue = makeQueue(dir, device: CaptureDevice(name: "Other", model: "iPad"), clientLabel: "ios/9 (9)")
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

        #expect(await deliverAll(queue, uploads).delivered == 1)
        let form = try #require(uploads.forms().first)
        #expect(form.field("capturedAt") == "2026-10-26T16:03:12.345Z")
        #expect(form.field("deviceName") == "Test iPhone" && form.field("client") == "watchos/1.0 (3)")
        #expect(form.field("context") == "life" && form.field("latitude") == "1.0")
        #expect(form.file("audio")?.data == Data("m4a-bytes".utf8))
    }

    @Test func missingPayloadIsRejectedNotBlocking() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads()
        let queue = makeQueue(dir)
        let item = try await queue.enqueue(CaptureDraft(.file(Data("x".utf8), fileName: "a.png"), capturedAt: baseDate))
        try await queue.enqueue(dictation("next", at: 1))
        try FileManager.default.removeItem(at: dir.url.appendingPathComponent(item.sequenceKey + ".payload"))

        #expect(await deliverAll(queue, uploads).delivered == 1)
        #expect(try await queue.rejected().first?.state == .rejected(reason: "payloadMissing", message: "The file for this capture is missing."))
    }
}
