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

/// iOS kills a process suspended while it holds a file lock in the App Group
/// container (`0xdead10cc`). The queue takes its lock only inside a process
/// assertion that is still in force after the lock is released.
@Suite(.serialized) struct SuspensionTests {
    /// Stands in for the system's process assertion and watches the queue's lock.
    final class Assertion: @unchecked Sendable {
        let lockFile: URL
        private let mutex = NSLock()
        private var _active = false, _passes = 0, _deny = false
        private var _lockHeldAtStart = false, _lockHeldAtEnd = false, _tookLockOutside = false

        init(_ dir: TempDir) { lockFile = dir.url.appendingPathComponent(".queue.lock") }

        var active: Bool { mutex.withLock { _active } }
        var passes: Int { mutex.withLock { _passes } }
        var deny: Bool { get { mutex.withLock { _deny } } set { mutex.withLock { _deny = newValue } } }
        /// Some pass began or ended with the lock held: the assertion did not enclose it.
        var lockOutsideAssertion: Bool { mutex.withLock { _lockHeldAtStart || _lockHeldAtEnd || _tookLockOutside } }

        /// Whether another open file description can take the lock right now.
        func lockIsHeld() -> Bool {
            let fd = open(lockFile.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            return flock(fd, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK
        }

        func run(_ work: () -> Void) -> Bool {
            if deny { return false }
            let heldAtStart = lockIsHeld()
            mutex.withLock { _active = true; _passes += 1; _lockHeldAtStart = _lockHeldAtStart || heldAtStart }
            work()
            let heldAtEnd = lockIsHeld()
            mutex.withLock { _active = false; _lockHeldAtEnd = _lockHeldAtEnd || heldAtEnd }
            return true
        }

        /// Called from the session while the queue is inside its lock.
        func noteLockUse() {
            let held = lockIsHeld()
            mutex.withLock { if held && !_active { _tookLockOutside = true } }
        }
    }

    /// The fake daemon, reporting each call made while the queue holds its lock.
    struct WatchedSession: UploadSession {
        let inner: FakeUploads.Session
        let assertion: Assertion
        var identifier: String { inner.identifier }
        func upload(_ request: URLRequest, body: URL, label: String, notBefore: Date?) throws -> Int {
            #expect(assertion.active && assertion.lockIsHeld(), "a body is handed over only inside the lock, inside the assertion")
            return try inner.upload(request, body: body, label: label, notBefore: notBefore)
        }
        func outstanding() async -> [Int: String] { await inner.outstanding() }
        func cancel(_ task: Int) { assertion.noteLockUse(); inner.cancel(task) }
    }

    @Test func everyLockedPassRunsInsideTheAssertionAndEndsBeforeIt() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads()
        let assertion = Assertion(dir)
        let queue = makeQueue(dir, uninterrupted: { assertion.run($0) })
        let delivery = CaptureDelivery(queue: queue, session: WatchedSession(inner: uploads.session(), assertion: assertion))
        await uploads.attach { await delivery.handle($0) }
        let item = try await queue.enqueue(dictation("said while the phone was locking"))

        let started = await delivery.start() // reconcile, then dispatch
        #expect(started.started == 1)
        #expect(assertion.passes >= 2, "reconcile and dispatch each ran inside the assertion")
        let beforeCompletion = assertion.passes
        await uploads.finish(1) // completion, then the dispatch it frees
        #expect(assertion.passes >= beforeCompletion + 2)
        #expect(try await queue.delivered().map(\.id) == [item.id])
        #expect(!assertion.lockOutsideAssertion, "the lock was never held outside the assertion")
        #expect(!assertion.lockIsHeld(), "and is released when the work ends")
    }

    @Test func noTimeFromTheSystemMeansNothingIsLockedOrSent() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads()
        let assertion = Assertion(dir)
        let queue = makeQueue(dir, uninterrupted: { assertion.run($0) })
        let session = WatchedSession(inner: uploads.session(), assertion: assertion)
        let item = try await queue.enqueue(dictation("a"))

        assertion.deny = true
        let refused = await queue.dispatch(session)
        #expect(refused.started == 0 && refused.problem != nil)
        #expect(uploads.uploads.isEmpty && dir.bodies().isEmpty)
        #expect(!assertion.lockIsHeld())

        assertion.deny = false
        #expect(await queue.dispatch(session).started == 1, "the item was left as it was and goes on the next pass")
        #expect(try await queue.pending().map(\.id) == [item.id])
    }

    /// One process whose queue runs under the stand-in assertion.
    private func process(_ dir: TempDir, _ uploads: FakeUploads, _ assertion: Assertion) async -> (CaptureQueue, CaptureDelivery) {
        let queue = makeQueue(dir, uninterrupted: { assertion.run($0) })
        let delivery = CaptureDelivery(queue: queue, session: WatchedSession(inner: uploads.session(), assertion: assertion))
        await uploads.attach { await delivery.handle($0) }
        return (queue, delivery)
    }

    @Test func aCompletionSkippedForWantOfTimeIsRecoveredByTheNextDispatch() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads()
        let assertion = Assertion(dir)
        let (queue, delivery) = await process(dir, uploads, assertion)
        let item = try await queue.enqueue(dictation("a"))
        #expect(await delivery.start().started == 1)

        assertion.deny = true
        await uploads.finish(1) // the task ended; its answer cannot be recorded
        let stuck = try #require(try await queue.pending().first)
        #expect(stuck.id == item.id && stuck.upload != nil, "the claim stays, and with it a slot")

        assertion.deny = false
        uploads.script([.http(200, duplicateBody)]) // the service already has it
        #expect(await delivery.send(now: false).started == 1, "the claim is released and the item goes again")
        #expect(uploads.uploads.count == 2)
        await uploads.finish(2)
        #expect(try await queue.delivered().map(\.id) == [item.id])
        let after = await delivery.send(now: false)
        #expect(after.uploading == 0 && after.pending == 0, "no slot is left occupied")
        #expect(dir.bodies().isEmpty)
    }

    @Test func aFirstReconcileSkippedForWantOfTimeIsRepeatedByTheNextDispatch() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads()
        let first = AppProcess(dir, uploads)
        let item = try await first.queue.enqueue(dictation("a"))
        await first.launch(uploads)
        uploads.detach()
        uploads.drop(1) // the system dropped the task without a word

        let assertion = Assertion(dir)
        assertion.deny = true
        let (queue, delivery) = await process(dir, uploads, assertion)
        #expect(await delivery.start().problem != nil, "reconcile and dispatch both had no time")
        #expect(try await queue.pending().first?.upload != nil)

        assertion.deny = false
        #expect(await delivery.send(now: false).started == 1, "the claim of the gone task is released and the item goes again")
        #expect(uploads.uploads.count == 2)
        await uploads.finish(2)
        #expect(try await queue.delivered().map(\.id) == [item.id])
    }
}
