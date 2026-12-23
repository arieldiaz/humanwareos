import CryptoKit
import Foundation
import Testing
@testable import HumanwareKit

private let deviceId = "0123456789abcdef0123456789abcdef"
private let captureURL = URL(string: "https://os.example.test/voice-intake/device/capture")!

private func stored() -> FakeUploads.Reply { .http(201, #"{"status":"stored","bytes":1000}"#) }
private let duplicate = FakeUploads.Reply.http(200, #"{"status":"duplicate","bytes":1000}"#)
private let complete = FakeUploads.Reply.http(200, #"{"status":"complete"}"#)
private func missing(_ takes: [Int]) -> FakeUploads.Reply {
    .http(202, #"{"status":"accepted","missingTakes":\#(takes)}"#)
}
private func error(_ code: Int, _ name: String, extra: String = "") -> FakeUploads.Reply {
    .http(code, #"{"error":"\#(name)"\#(extra)}"#)
}

/// Sessions on a phone and the system's upload daemon, with a fresh process on demand.
struct VideoRig {
    let fixture: VideoFixture
    let uploads = FakeUploads()
    let pairing: MemoryPairingStore
    let device: PairedDevice

    init(paired: Bool = true) throws {
        fixture = VideoFixture()
        device = PairedDevice(deviceId: deviceId, captureURL: captureURL, pairedWith: "os.example.test", name: "Test iPhone",
                              key: try DeviceKey.generate(secureEnclave: false))
        pairing = MemoryPairingStore(paired ? device : nil)
    }

    var store: VideoSessionStore { fixture.store }
    func cleanup() { fixture.cleanup() }

    /// One app process's delivery over the daemon's "video" session.
    func process(random: Double = 0.5, pairing: (any PairingStore)? = nil, store: VideoSessionStore? = nil) -> VideoDelivery {
        let clock = fixture.clock
        return VideoDelivery(store: store ?? self.store, pairing: pairing ?? self.pairing, session: uploads.session("video"),
                             now: { clock.date }, random: { random })
    }

    /// What launch does: create the session (its stored events arrive), then reconcile and send.
    @discardableResult
    func launch(_ delivery: VideoDelivery) async -> VideoDispatch {
        await uploads.attach("video") { await delivery.handle($0) }
        return await delivery.start()
    }

    var open: [FakeUploads.Upload] { uploads.open("video") }

    /// The system finishes the one running task with `reply`.
    @discardableResult
    func answer(_ reply: FakeUploads.Reply) async throws -> FakeUploads.Upload {
        let upload = try #require(open.first)
        await uploads.finish(upload.task, with: reply)
        return upload
    }

    func record(_ id: String) throws -> VideoSessionRecord { try #require(store.record(id)) }
    func state(_ id: String, progress: Double? = nil) throws -> VideoSessionState {
        try record(id).state(paired: pairing.load() != nil, paused: store.isPaused, progress: progress, now: fixture.clock.date)
    }

    func verify(_ request: URLRequest, path: String, contentType: String) throws {
        let digest = try #require(request.value(forHTTPHeaderField: DeviceSignature.digestHeader))
        #expect(request.value(forHTTPHeaderField: DeviceSignature.deviceHeader) == deviceId)
        #expect(request.value(forHTTPHeaderField: "Content-Type") == contentType)
        #expect(request.url?.path == path && request.url?.host == "os.example.test")
        let canonical = DeviceSignature.canonical(method: "PUT", path: path, deviceId: deviceId, contentType: contentType, digest: digest)
        let signature = try #require(request.value(forHTTPHeaderField: DeviceSignature.signatureHeader).flatMap { Data(base64Encoded: $0) })
        let publicKey = try P256.Signing.PublicKey(derRepresentation: try #require(Data(base64Encoded: try device.key.publicKey())))
        #expect(try publicKey.isValidSignature(P256.Signing.ECDSASignature(derRepresentation: signature), for: Data(canonical.utf8)))
    }

    func bodies(_ id: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: store.sessionDirectory(id).path)) ?? []).filter { $0.hasSuffix(".body") }
    }
}

/// Wraps the daemon's session with progress the tests choose.
private struct ProgressSession: UploadSession {
    let base: FakeUploads.Session
    let fractions: [Int: Double]
    var identifier: String { base.identifier }
    func upload(_ request: URLRequest, body: URL, label: String, notBefore: Date?) throws -> Int {
        try base.upload(request, body: body, label: label, notBefore: notBefore)
    }
    func outstanding() async -> [Int: String] { await base.outstanding() }
    func cancel(_ task: Int) { base.cancel(task) }
    func progress() async -> [Int: Double] { fractions }
}

private struct UnreadablePairing: PairingStore {
    func load() throws -> PairedDevice? { throw CocoaError(.fileReadNoPermission) }
    func save(_ device: PairedDevice) throws {}
    func remove() throws {}
}

@Suite struct VideoDeliveryTests {
    @Test func anUnpairedPhoneRecordsAndWaitsThenSendsOncePaired() async throws {
        let rig = try VideoRig(paired: false); defer { rig.cleanup() }
        let record = try await rig.fixture.session()
        let delivery = rig.process()
        let result = await rig.launch(delivery)
        #expect(!result.paired && result.started == 0 && result.pending == 1 && rig.uploads.uploads.isEmpty)
        #expect(try rig.state(record.id) == .waiting(.notPaired))
        rig.pairing.save(rig.device)
        #expect(await delivery.send(now: false).started == 1)
    }

    @Test func eachTakeIsASignedPutFromItsOwnFileOnWiFiOnly() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        let record = try await rig.fixture.session(sizes: [1000])
        await rig.launch(rig.process())
        let upload = try #require(rig.uploads.uploads.first)
        #expect(rig.uploads.uploads.count == 1)
        #expect(upload.request.httpMethod == "PUT" && upload.request.allowsCellularAccess == false)
        #expect(upload.request.url?.absoluteString == "https://os.example.test/voice-intake/device/video/\(record.id)/takes/1")
        try rig.verify(upload.request, path: "/voice-intake/device/video/\(record.id)/takes/1", contentType: "video/quicktime")
        #expect(upload.request.value(forHTTPHeaderField: DeviceSignature.digestHeader) == record.takes[0].sha256)
        #expect(upload.bodyFile == rig.store.takeURL(record.id, 1), "the take's own file, not a copy")
        #expect(upload.label == "\(record.id)/take/1" && upload.notBefore == nil)
        #expect(try rig.state(record.id) == .sending(0))
    }

    @Test func theManifestFollowsTheTakesAndTheSessionIsDeliveredWhenItAnswers200() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        let record = try await rig.fixture.session(sizes: [1000, 2000])
        await rig.launch(rig.process())
        #expect(rig.open.count == 1, "one upload at a time")
        try await rig.answer(stored())
        #expect(rig.uploads.uploads.map(\.label) == ["\(record.id)/take/1", "\(record.id)/take/2"])
        try await rig.answer(duplicate)
        let manifest = try #require(rig.open.first)
        #expect(manifest.label == "\(record.id)/manifest")
        try rig.verify(manifest.request, path: "/voice-intake/device/video/\(record.id)", contentType: "application/json")
        #expect(manifest.body == (try #require(try rig.record(record.id).manifest).encoded()))
        #expect(manifest.request.value(forHTTPHeaderField: DeviceSignature.digestHeader) == SHA256.hash(data: manifest.body).map { String(format: "%02x", $0) }.joined())
        #expect(try rig.state(record.id, progress: 0.5) == .sending(0.5))
        #expect(rig.bodies(record.id).count == 1)

        try await rig.answer(complete)
        let done = try rig.record(record.id)
        // Stored to the second: the record's dates carry no fractions.
        #expect(abs(try #require(done.delivery.deliveredAt).timeIntervalSince(rig.fixture.clock.date)) < 1)
        #expect(done.delivery.storedTakes == [1, 2] && done.delivery.claim == nil)
        #expect(try rig.state(record.id) == .sent)
        #expect(rig.bodies(record.id).isEmpty && rig.open.isEmpty)
        #expect(rig.uploads.uploads.count == 3 && FileManager.default.fileExists(atPath: rig.store.takeURL(record.id, 1).path), "kept for 30 days")
    }

    @Test func aTakeAnsweredWithoutItsBodyIsStillStoredAndSoIsAManifestOf200() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        let record = try await rig.fixture.session()
        await rig.launch(rig.process())
        try await rig.answer(.http(201, ""))
        try await rig.answer(.http(200, ""))
        #expect(try rig.state(record.id) == .sent)
    }

    @Test func aTakeTheServiceHoldsWithAnotherDigestIsRefused() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        let record = try await rig.fixture.session()
        await rig.launch(rig.process())
        try await rig.answer(.http(201, #"{"status":"stored","bytes":1000,"sha256":"not-ours"}"#))
        guard case .refused(let message) = try rig.state(record.id) else { Issue.record("expected a refusal"); return }
        #expect(message.contains("different take 1"))
    }

    @Test func missingTakesAreSentAgainThenTheManifestAgain() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        let record = try await rig.fixture.session(sizes: [1000, 2000])
        await rig.launch(rig.process())
        try await rig.answer(stored())
        try await rig.answer(stored())
        try await rig.answer(missing([2])) // the service lost take 2
        let again = try #require(rig.open.first)
        #expect(again.label == "\(record.id)/take/2" && again.notBefore == nil, "the first 202 is answered at once")
        try await rig.answer(stored())
        #expect(try #require(rig.open.first).label == "\(record.id)/manifest")
        try await rig.answer(complete)
        #expect(rig.uploads.uploads.map(\.label).map { String($0.dropFirst(33)) } == ["take/1", "take/2", "manifest", "take/2", "manifest"])
        #expect(try rig.state(record.id) == .sent)
    }

    @Test func aServiceThatKeepsAskingMakesThePhoneWaitBetweenRounds() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        let record = try await rig.fixture.session()
        await rig.launch(rig.process())
        try await rig.answer(stored())
        try await rig.answer(missing([1]))
        try await rig.answer(stored())
        try await rig.answer(missing([1]))
        let waiting = try #require(rig.open.first)
        #expect(waiting.label.hasSuffix("/take/1") && waiting.notBefore == rig.fixture.clock.date.addingTimeInterval(4))
        #expect(try rig.state(record.id) == .waiting(.retrying("Your mini has not got every part of this session yet.")) || rig.state(record.id) == .sending(0))
    }

    enum Next { case refused(String), paused, retry }

    @Test(arguments: [
        (error(409, "take_conflict"), Next.refused("different take 1")),
        (error(400, "bad_request"), .refused("could not read take 1")),
        (.http(413, #"{"error":"oversized"}"#), .refused("bigger than your mini accepts")),
        (error(415, "unsupported_video"), .refused("does not recognise take 1 as a movie")),
        (error(507, "insufficient_storage"), .refused("almost out of room")),
        (.http(401, ""), .paused),
        (.http(403, #"{"error":"forbidden"}"#), .paused),
        (.http(302, ""), .paused),
        (.http(200, "<html>Sign in</html>", contentType: "text/html"), .paused),
        (.http(408, #"{"error":"idle_timeout"}"#), .retry),
        (.http(429, #"{"error":"busy"}"#), .retry),
        (.http(503, ""), .retry),
        (.failure(.networkConnectionLost), .retry),
        (.failure(.cancelled), .retry),
        (error(400, "body_mismatch"), .retry),
    ] as [(FakeUploads.Reply, Next)])
    func theServicesAnswerToATakeIsReadAsTheContractSays(_ reply: FakeUploads.Reply, _ next: Next) async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        let record = try await rig.fixture.session()
        let delivery = rig.process()
        await rig.launch(delivery)
        try await rig.answer(reply)
        switch next {
        case .refused(let words):
            guard case .refused(let message) = try rig.state(record.id) else { Issue.record("expected a refusal, got \(try rig.state(record.id))"); return }
            #expect(message.contains(words), "\(message)")
            #expect(rig.open.isEmpty && rig.uploads.uploads.count == 1 && rig.bodies(record.id).isEmpty)
            #expect(await delivery.send(now: true).started == 0, "a refused session is not sent again by itself")
        case .paused:
            #expect(try rig.state(record.id) == .waiting(.pairingRefused) && rig.store.isPaused)
            #expect(rig.open.isEmpty && rig.uploads.uploads.count == 1)
            #expect(await delivery.send(now: false).started == 0)
            #expect(await delivery.send(now: true).started == 1, "the owner is back: the pairing is tried again")
        case .retry:
            let again = try #require(rig.open.first)
            #expect(rig.uploads.uploads.count == 2 && again.label == "\(record.id)/take/1")
            #expect(again.notBefore == rig.fixture.clock.date.addingTimeInterval(2), "the system waits out the backoff")
            #expect(try rig.record(record.id).delivery.attempts == 1 && rig.record(record.id).delivery.lastError != nil)
            guard case .waiting(.retrying) = try rig.state(record.id) else { Issue.record("expected waiting"); return }
        }
    }

    @Test func theManifestsRefusalsAreReadToo() async throws {
        let cases: [(FakeUploads.Reply, String)] = [
            (error(409, "take_mismatch", extra: #","takes":[1]"#), "take 1"),
            (error(400, "malformed"), "could not read the session's details"),
        ]
        for (reply, words) in cases {
            let rig = try VideoRig(); defer { rig.cleanup() }
            let record = try await rig.fixture.session()
            await rig.launch(rig.process())
            try await rig.answer(stored())
            try await rig.answer(reply)
            guard case .refused(let message) = try rig.state(record.id) else { Issue.record("expected a refusal"); return }
            #expect(message.contains(words), "\(message)")
            #expect(rig.bodies(record.id).isEmpty)
        }
    }

    @Test func aManifestChangedAfterTheMiniFinishedTheSessionIsDeliveredNotRefused() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        let record = try await rig.fixture.session()
        let delivery = rig.process()
        await rig.launch(delivery)
        try await rig.answer(stored())
        try await rig.answer(error(409, "session_complete"))
        let done = try rig.record(record.id)
        #expect(try rig.state(record.id) == .sent)
        #expect(abs(try #require(done.delivery.deliveredAt).timeIntervalSince(rig.fixture.clock.date)) < 1)
        #expect(done.delivery.lateChange && done.delivery.refusal == nil && done.delivery.claim == nil)
        #expect(done.events.last?.kind == "late-change")
        #expect(rig.open.isEmpty && rig.bodies(record.id).isEmpty)
        let row = VideoSessionRow.list([done], paired: true, paused: false)[0]
        #expect(row.status == "Sent · kept 30 days" && !row.canRetry && !row.isUndelivered && !row.isWarning)
        #expect(row.note?.contains("did not reach the mini") == true && row.note?.contains("thread") == true)
        // The thirty-day rule applies as for any sent session.
        rig.fixture.clock.advance(30 * 24 * 3600 + 1)
        await delivery.send(now: false)
        #expect(rig.store.record(record.id) == nil)
    }

    @Test func aTakeRefusedBecauseTheSessionWasAlreadyCompleteStaysRefused() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        let record = try await rig.fixture.session()
        await rig.launch(rig.process())
        try await rig.answer(error(409, "session_complete"))
        guard case .refused(let message) = try rig.state(record.id) else { Issue.record("expected a refusal"); return }
        #expect(message.contains("already finished this session") && message.contains("take 1"))
        #expect(try !rig.record(record.id).delivery.lateChange && rig.record(record.id).delivery.deliveredAt == nil)
    }

    @Test func backoffGrowsThenTheOwnerBeingHereSendsAtOnce() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        let record = try await rig.fixture.session()
        let delivery = rig.process()
        await rig.launch(delivery)
        for delay in [2.0, 4, 8] {
            try await rig.answer(.http(503, ""))
            #expect(rig.open.first?.notBefore == rig.fixture.clock.date.addingTimeInterval(delay))
        }
        let waiting = try #require(rig.open.first)
        await delivery.send(now: false)
        #expect(rig.open.first?.task == waiting.task, "without the owner the wait stands")
        await delivery.send(now: true)
        #expect(rig.uploads.cancelled.contains(waiting.task))
        #expect(rig.open.count == 1 && rig.open[0].notBefore == nil && rig.open[0].task != waiting.task)
        #expect(try rig.record(record.id).delivery.attempts == 3)
    }

    @Test func threeDamagedAnswersInARowRefuseTheSession() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        let record = try await rig.fixture.session()
        await rig.launch(rig.process())
        for _ in 0..<2 { try await rig.answer(error(400, "body_mismatch")) }
        #expect(try rig.state(record.id) != .refused("x") && rig.open.count == 1)
        try await rig.answer(error(400, "body_mismatch"))
        guard case .refused(let message) = try rig.state(record.id) else { Issue.record("expected a refusal"); return }
        #expect(message.contains("keeps arriving damaged") && rig.open.isEmpty)
    }

    @Test func retryPutsARefusedSessionBackInLine() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        let record = try await rig.fixture.session()
        let delivery = rig.process()
        await rig.launch(delivery)
        try await rig.answer(error(507, "insufficient_storage"))
        #expect(rig.open.isEmpty)
        await delivery.retry(record.id)
        #expect(try rig.record(record.id).delivery.refusal == nil && rig.open.count == 1 && rig.open[0].label.hasSuffix("/take/1"))
        try await rig.answer(stored())
        try await rig.answer(complete)
        #expect(try rig.state(record.id) == .sent)
    }

    @Test func aTakeFileThatWentMissingIsRefusedBeforeAnythingIsSent() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        let record = try await rig.fixture.session(sizes: [1000])
        try FileManager.default.removeItem(at: rig.store.takeURL(record.id, 1))
        await rig.launch(rig.process())
        #expect(rig.uploads.uploads.isEmpty)
        guard case .refused(let message) = try rig.state(record.id) else { Issue.record("expected a refusal"); return }
        #expect(message.contains("take 1"))
    }

    @Test func anUnreadablePairingSendsNothingAndSaysSo() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        try await rig.fixture.session()
        let result = await rig.launch(rig.process(pairing: UnreadablePairing()))
        #expect(result.problem != nil && result.started == 0 && rig.uploads.uploads.isEmpty)
    }

    // MARK: Sessions in order

    @Test func sessionsGoOneAtATimeOldestFirst() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        let first = try await rig.fixture.session(sizes: [100])
        let second = try await rig.fixture.session(sizes: [200])
        await rig.launch(rig.process())
        for reply in [stored(), complete, stored(), complete] {
            #expect(rig.open.count == 1)
            try await rig.answer(reply)
        }
        #expect(rig.uploads.uploads.map(\.label).map { String($0.prefix(32)) } == [first.id, first.id, second.id, second.id])
        #expect(try rig.state(first.id) == .sent && rig.state(second.id) == .sent)
    }

    // MARK: Relaunch

    @Test func killedWithAnUploadOutRelaunchSendsNothingTwice() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        let record = try await rig.fixture.session()
        await rig.launch(rig.process())
        rig.uploads.detach("video")

        let relaunched = rig.process()
        let result = await rig.launch(relaunched)
        #expect(result.started == 0 && result.uploading == 1 && rig.uploads.uploads.count == 1 && rig.uploads.cancelled.isEmpty)
        #expect(try rig.record(record.id).delivery.claim?.task == 1)
        try await rig.answer(stored())
        try await rig.answer(complete)
        #expect(try rig.state(record.id) == .sent && rig.bodies(record.id).isEmpty)
    }

    @Test func aTaskThatFinishedWhileNoProcessListenedIsRecordedAtRelaunch() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        let record = try await rig.fixture.session()
        await rig.launch(rig.process())
        rig.uploads.detach("video")
        await rig.uploads.finish(1, with: stored())
        #expect(try rig.record(record.id).delivery.storedTakes.isEmpty, "nothing is recorded while no process listens")

        await rig.launch(rig.process())
        #expect(try rig.record(record.id).delivery.storedTakes == [1])
        #expect(rig.open.map(\.label) == ["\(record.id)/manifest"], "and the manifest follows at once")
    }

    @Test func aTaskTheSystemDroppedIsSentAgainOnce() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        let record = try await rig.fixture.session()
        await rig.launch(rig.process())
        rig.uploads.detach("video")
        rig.uploads.drop(1) // force quit: the system cancels it and reports nothing

        let relaunched = rig.process()
        #expect(await rig.launch(relaunched).started == 1)
        #expect(await relaunched.send(now: false).started == 0, "reconciled once per process")
        #expect(rig.uploads.uploads.count == 2 && rig.open.map(\.task) == [2])
        try await rig.answer(stored())
        try await rig.answer(complete)
        #expect(try rig.state(record.id) == .sent && rig.uploads.uploads.count == 3)
    }

    @Test func aTaskNoRecordKnowsIsCancelled() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        try await rig.fixture.session()
        let stray = rig.fixture.root.appendingPathComponent("stray")
        try Data("stray".utf8).write(to: stray)
        let task = try rig.uploads.session("video").upload(URLRequest(url: captureURL), body: stray, label: "elsewhere", notBefore: nil)
        await rig.launch(rig.process())
        #expect(rig.uploads.cancelled == [task])
    }

    @Test func aConfirmationArrivingAfterTheClaimWasReleasedStillCountsAndTheNewTaskIsDropped() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        rig.uploads.listsUnreported = false
        let record = try await rig.fixture.session()
        await rig.launch(rig.process())
        rig.uploads.detach("video")
        await rig.uploads.finish(1, with: stored())

        let relaunched = rig.process()
        #expect(await relaunched.start().started == 1, "reconciled before the session reported: the take goes again")
        await rig.uploads.attach("video") { await relaunched.handle($0) }
        await rig.uploads.flush("video")
        #expect(try rig.record(record.id).delivery.storedTakes == [1])
        #expect(rig.uploads.cancelled == [2], "the second upload of the same take is not needed")
        #expect(rig.open.map(\.label) == ["\(record.id)/manifest"] && rig.bodies(record.id).count == 1)
    }

    @Test func aPausedPairingStaysPausedAcrossARelaunch() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        let record = try await rig.fixture.session()
        await rig.launch(rig.process())
        try await rig.answer(.http(401, ""))
        rig.uploads.detach("video")
        let relaunched = rig.process()
        let result = await rig.launch(relaunched)
        #expect(result.unauthorized && result.started == 0 && rig.uploads.uploads.count == 1)
        #expect(try rig.state(record.id) == .waiting(.pairingRefused))
        #expect(await relaunched.send(now: true).started == 1)
        #expect(!rig.store.isPaused)
    }

    // MARK: The note hold

    @Test func theManifestWaitsWhileTheSavedScreenIsShowingAndTheTakesDoNot() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        let record = try await rig.fixture.session()
        let delivery = rig.process()
        await delivery.holdManifest(record.id)
        await rig.launch(delivery)
        #expect(rig.open.map(\.label) == ["\(record.id)/take/1"], "takes go at once")
        try await rig.answer(stored())
        #expect(rig.open.isEmpty && rig.uploads.uploads.count == 1, "the manifest waits for Done")
        #expect(await delivery.send(now: true).started == 0, "even with the owner here")
        #expect(try rig.state(record.id) == .saved)

        try rig.store.setNote(record.id, "Toss kept drifting left")
        try rig.store.setLabel(record.id, "tennis")
        await delivery.releaseManifest(record.id)
        let manifest = try #require(rig.open.first)
        #expect(manifest.label == "\(record.id)/manifest")
        let sent = try #require(JSONSerialization.jsonObject(with: manifest.body) as? [String: Any])
        #expect(sent["note"] as? String == "Toss kept drifting left" && sent["label"] as? String == "tennis")
    }

    @Test func aHeldSessionDoesNotHoldBackAnother() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        let held = try await rig.fixture.session(sizes: [100])
        let other = try await rig.fixture.session(sizes: [200])
        let delivery = rig.process()
        await delivery.holdManifest(held.id)
        await rig.launch(delivery)
        try await rig.answer(stored())
        #expect(rig.open.map(\.label) == ["\(other.id)/take/1"])
        try await rig.answer(stored())
        try await rig.answer(complete)
        #expect(try rig.state(other.id) == .sent && rig.state(held.id) == .saved)
        await delivery.releaseManifest(held.id)
        #expect(rig.open.map(\.label) == ["\(held.id)/manifest"])
    }

    @Test func theHoldBelongsToTheProcessSoARelaunchedAppSendsTheManifest() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        let record = try await rig.fixture.session()
        let delivery = rig.process()
        await delivery.holdManifest(record.id)
        await rig.launch(delivery)
        try await rig.answer(stored())
        rig.uploads.detach("video")
        await rig.launch(rig.process())
        #expect(rig.open.map(\.label) == ["\(record.id)/manifest"], "nobody is typing in a process that has just started")
    }

    @Test func changingTheWordsOfAManifestInFlightCallsItBackAndSendsTheNewOnes() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        let record = try await rig.fixture.session()
        let delivery = rig.process()
        await rig.launch(delivery)
        try await rig.answer(stored())
        let old = try #require(rig.open.first)
        try rig.store.setNote(record.id, "Added from Settings")
        await delivery.edited(record.id)
        #expect(rig.uploads.cancelled == [old.task])
        let new = try #require(rig.open.first)
        let resent = try #require(JSONSerialization.jsonObject(with: new.body) as? [String: Any])
        #expect(new.task != old.task && resent["note"] as? String == "Added from Settings")
        await rig.uploads.flush("video") // the cancelled task reports; it changes nothing
        #expect(rig.open.map(\.task) == [new.task] && rig.bodies(record.id).count == 1)
        try await rig.answer(complete)
        #expect(try rig.state(record.id) == .sent)
        #expect(throws: VideoSessionError.closed) { try rig.store.setNote(record.id, "too late") }
    }

    // MARK: Deleting, progress, expiry

    @Test func deletingASessionCancelsItsUploadAndRemovesItsFiles() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        let record = try await rig.fixture.session()
        let delivery = rig.process()
        await rig.launch(delivery)
        try await delivery.discard(record.id)
        #expect(rig.uploads.cancelled == [1] && rig.store.record(record.id) == nil)
        #expect(!FileManager.default.fileExists(atPath: rig.store.takeURL(record.id, 1).path))
        await rig.uploads.flush("video")
        #expect(rig.open.isEmpty)
    }

    @Test func progressIsTheShareOfAllBytesTheServiceHas() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        let record = try await rig.fixture.session(sizes: [1000, 3000])
        let delivery = rig.process()
        await rig.launch(delivery)
        try await rig.answer(stored())
        let task = try #require(rig.open.first).task
        let measured = VideoDelivery(store: rig.store, pairing: rig.pairing,
                                     session: ProgressSession(base: rig.uploads.session("video"), fractions: [task: 0.5]))
        #expect(await measured.progress() == [record.id: 0.625])
        #expect(await delivery.progress().isEmpty, "a session that cannot say shows none")
        try await rig.answer(stored())
        let manifestTask = try #require(rig.open.first).task
        let late = VideoDelivery(store: rig.store, pairing: rig.pairing,
                                 session: ProgressSession(base: rig.uploads.session("video"), fractions: [manifestTask: 1]))
        #expect(await late.progress() == [record.id: 0.99], "never 100% until the mini says so")
    }

    @Test func sentSessionsLeaveAfterThirtyDaysWhenDeliveryRuns() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        let sent = try await rig.fixture.session()
        let delivery = rig.process()
        await rig.launch(delivery)
        try await rig.answer(stored())
        try await rig.answer(complete)
        let unsent = try await rig.fixture.session()
        let held = rig.process()
        await held.holdManifest(unsent.id)
        rig.fixture.clock.advance(30 * 24 * 3600 + 1)
        await held.send(now: false)
        #expect(rig.store.record(sent.id) == nil && rig.store.record(unsent.id) != nil)
    }

    @Test func aCompletionForNothingWeSentIsIgnored() async throws {
        let rig = try VideoRig(); defer { rig.cleanup() }
        let record = try await rig.fixture.session()
        let delivery = rig.process()
        for label in [nil, "", "short", String(repeating: "a", count: 32) + "/take/1", record.id + "/take/200", record.id + "/other"] as [String?] {
            await delivery.handle(UploadCompletion(session: "video", task: 9, label: label, result: .response(status: 201, contentType: nil, body: Data())))
        }
        #expect(try rig.record(record.id).delivery.storedTakes.isEmpty)
    }
}
