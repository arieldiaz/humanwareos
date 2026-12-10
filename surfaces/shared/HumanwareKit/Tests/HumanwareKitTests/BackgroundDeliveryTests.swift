import Foundation
import Testing
@testable import HumanwareKit

/// One app process: the shared queue and its delivery over the session the
/// fake system holds. A new `AppProcess` on the same directory and daemon is a
/// relaunch: nothing in memory survives, the files and the system's tasks do.
struct AppProcess {
    let queue: CaptureQueue
    let delivery: CaptureDelivery

    init(_ dir: TempDir, _ uploads: FakeUploads, session: String = "app", reported: Reports? = nil,
         credentials: any CaptureCredentialProvider = StaticCredentials(testHeaders)) {
        queue = makeQueue(dir, credentials: credentials)
        delivery = CaptureDelivery(queue: queue, session: uploads.session(session),
                                   afterDelivery: { await reported?.add() })
    }

    /// What launch does: create the session (its stored events arrive), then reconcile and send.
    @discardableResult
    func launch(_ uploads: FakeUploads, session: String = "app") async -> DispatchResult {
        let delivery = delivery
        await uploads.attach(session) { await delivery.handle($0) }
        return await delivery.start()
    }
}

actor Reports {
    private(set) var count = 0
    func add() { count += 1 }
}

@Suite(.serialized) struct BackgroundDeliveryTests {
    @Test func uploadFinishedWhileSuspendedIsRecordedAtRelaunch() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads()
        let first = AppProcess(dir, uploads)
        let item = try await first.queue.enqueue(dictation("said on the Lock Screen"))
        #expect(await first.launch(uploads).started == 1)
        // Suspended, then terminated by the system; the upload goes on without it.
        uploads.detach()
        await uploads.finish(1)
        #expect(try await first.queue.pending().map(\.id) == [item.id], "nothing is recorded while no process listens")

        let relaunched = AppProcess(dir, uploads)
        await relaunched.launch(uploads)
        #expect(try await relaunched.queue.delivered().map(\.id) == [item.id])
        #expect(uploads.uploads.count == 1)
        #expect(dir.bodies().isEmpty)
    }

    @Test func killedWithAnUploadOutRelaunchReconcilesWithoutASecondUpload() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads()
        let first = AppProcess(dir, uploads)
        try await adoptAudio(Data(repeating: 1, count: 4096), into: first.queue, dir: dir)
        await first.launch(uploads)
        uploads.detach()

        let relaunched = AppProcess(dir, uploads)
        let result = await relaunched.launch(uploads)
        #expect(result == DispatchResult(started: 0, uploading: 1, pending: 1, unauthorized: false))
        #expect(uploads.uploads.count == 1 && uploads.cancelled.isEmpty)
        #expect(dir.bodies().count == 1, "the body stays while its task runs")
        await uploads.finish(1)
        #expect(try await relaunched.queue.delivered().count == 1)
        #expect(uploads.uploads.count == 1 && dir.bodies().isEmpty)
    }

    @Test func aTaskTheSystemDroppedIsSentAgainOnce() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads()
        let first = AppProcess(dir, uploads)
        try await first.queue.enqueue(dictation("a"))
        await first.launch(uploads)
        let lostBody = try #require(uploads.uploads.first?.bodyFile)
        uploads.detach()
        uploads.drop(1) // force quit: the system cancels it and reports nothing

        let relaunched = AppProcess(dir, uploads)
        #expect(await relaunched.launch(uploads).started == 1)
        #expect(!FileManager.default.fileExists(atPath: lostBody.path))
        #expect(await relaunched.launch(uploads).started == 0, "reconciled once per process")
        await uploads.finish(2)
        #expect(uploads.uploads.count == 2)
        #expect(try await relaunched.queue.delivered().count == 1)
        #expect(dir.bodies().isEmpty)
    }

    /// If the system lists a finished-but-unreported task as gone before it
    /// reports it, the item is sent again; the late confirmation still counts,
    /// and the second upload is cancelled.
    @Test func aConfirmationArrivingAfterReconciliationStillCounts() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads()
        uploads.listsUnreported = false
        let first = AppProcess(dir, uploads)
        let item = try await first.queue.enqueue(dictation("a"))
        await first.launch(uploads)
        uploads.detach()
        await uploads.finish(1)

        let relaunched = AppProcess(dir, uploads)
        #expect(await relaunched.delivery.start().started == 1) // reconciled before the session reported
        let delivery = relaunched.delivery
        await uploads.attach { await delivery.handle($0) }
        await uploads.flush()
        #expect(try await relaunched.queue.delivered().map(\.id) == [item.id])
        #expect(uploads.cancelled == [2])
        #expect(try await relaunched.queue.delivered().first?.upload == nil && dir.bodies().isEmpty)
    }

    @Test(arguments: [
        (FakeUploads.Reply.http(200, duplicateBody), "delivered"),
        (.http(413, #"{"error":"tooLarge","message":"Too big"}"#), "refused"),
        (.http(401, ""), "paused"),
        (.http(503, ""), "retrying"),
        (.failure(.networkConnectionLost), "retrying"),
    ])
    func theServiceAnswerIsReadAsInTheForeground(_ reply: FakeUploads.Reply, _ expected: String) async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads([reply])
        let reports = Reports()
        let app = AppProcess(dir, uploads, reported: reports)
        try await app.queue.enqueue(dictation("a"))
        await app.launch(uploads)
        await uploads.finish(1)
        let records = try await app.queue.pending() + app.queue.rejected() + app.queue.delivered()
        let record = try #require(records.first)
        switch expected {
        case "delivered":
            #expect(record.state == .delivered(at: baseDate, captureId: "cap-1"))
            #expect(await reports.count == 1)
        case "refused":
            #expect(record.state == .rejected(reason: "tooLarge", message: "Too big"))
            #expect(uploads.open().isEmpty)
        case "paused":
            #expect(record.state == .pending && record.attempts == 0 && record.upload == nil)
            #expect(await app.delivery.send(now: false).unauthorized)
            #expect(uploads.uploads.count == 1)
        default:
            #expect(record.state == .pending && record.attempts == 1 && record.lastError != nil)
            #expect(uploads.open().first?.notBefore == baseDate.addingTimeInterval(2))
        }
        if expected != "delivered" { #expect(await reports.count == 0) }
        #expect(dir.bodies().count == (expected == "retrying" ? 1 : 0))
    }

    @Test func bodyFilesNeverOutliveTheirUploads() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads()
        let app = AppProcess(dir, uploads)
        let discarded = try await app.queue.enqueue(dictation("discarded", at: 0))
        try await app.queue.enqueue(dictation("kept", at: 1))
        await app.launch(uploads)
        #expect(dir.bodies().count == 2)

        // A stray body from a pass that stopped before committing its claim.
        try Data("stray".utf8).write(to: dir.url.appendingPathComponent("uploads/stray.body"))
        // The owner deletes an item while it uploads.
        try await app.queue.discard(discarded.id)
        await app.delivery.send(now: false)
        #expect(dir.bodies().count == 1)
        await uploads.finish(1) // the discarded item's task reports; nothing to record
        await uploads.finish(2)
        #expect(dir.bodies().isEmpty)

        // A session that cannot take a task: no claim, no body.
        uploads.refuseUploads = true
        try await app.queue.enqueue(dictation("refused by the session", at: 2))
        #expect(await app.delivery.send(now: true).started == 0)
        #expect(dir.bodies().isEmpty)
        #expect(try await app.queue.pending().first?.lastError?.hasPrefix("Could not prepare the upload") == true)
    }

    @Test func aClaimLeftByAnotherProcessIsReleasedAfterTheLimit() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads()
        let share = makeQueue(dir)
        try await share.enqueue(dictation("shared"))
        await share.dispatch(uploads.session("share"))
        uploads.drop(1) // the extension's task vanished without a word

        let day = makeQueue(dir, now: baseDate.addingTimeInterval(CaptureQueue.foreignClaimLimit - 60))
        #expect(await day.dispatch(uploads.session("app")).started == 0)
        let later = makeQueue(dir, now: baseDate.addingTimeInterval(CaptureQueue.foreignClaimLimit + 60))
        #expect(await later.dispatch(uploads.session("app")).started == 1)
        #expect(dir.bodies().count == 1)
    }
}
