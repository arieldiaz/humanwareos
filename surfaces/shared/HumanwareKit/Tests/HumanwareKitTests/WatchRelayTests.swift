import Foundation
import SyntheticAudio
import Testing
@testable import HumanwareKit

let watchDevice = CaptureDevice(name: "Test Watch", model: "Apple Watch")
let watchClient = "watchos/1.0 (12)"

/// A settable clock for retention and re-send windows.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = baseDate
    var now: Date { lock.withLock { date } }
    func advance(_ seconds: TimeInterval) { lock.withLock { date += seconds } }
}

/// WatchConnectivity as these tests need it. Transfers and receipts wait in
/// the "system" until a test delivers them; they can be lost, duplicated or
/// corrupted, and while undelivered a transfer is outstanding.
actor FakeWatchConnectivity: WatchFileLink, WatchReceiptLink {
    private let wire: URL
    private var files: [(copy: URL, transfer: WatchTransfer)] = []
    private var receipts: [WatchReceipt] = []
    private(set) var transfers = 0

    init(wire: URL) { self.wire = wire }

    /// False until "activated", as WatchConnectivity refuses a transfer before activation.
    var activated = true

    func setActivated(_ value: Bool) { activated = value }

    func transfer(_ file: URL, _ transfer: WatchTransfer) -> Bool {
        guard activated else { return false }
        try? FileManager.default.createDirectory(at: wire, withIntermediateDirectories: true)
        let copy = wire.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.copyItem(at: file, to: copy)
        files.append((copy, transfer))
        transfers += 1
        return true
    }

    func outstanding() -> Set<String> { Set(files.map(\.transfer.identity.sequenceKey)) }

    func send(_ receipt: WatchReceipt) -> Bool {
        guard activated else { return false }
        receipts.append(receipt)
        return true
    }

    var pendingReceipts: [WatchReceipt] { receipts }

    /// Delivers every queued file the way the delegate callback sees it:
    /// staged synchronously, then deleted by the system. Then the phone processes.
    func deliverFiles(to inbox: WatchInbox, duplicate: Bool = false, corrupt: Bool = false, process: Bool = true) async {
        for (copy, transfer) in files {
            for _ in 0..<(duplicate ? 2 : 1) {
                let received = wire.appendingPathComponent("received-\(UUID().uuidString)")
                try? FileManager.default.copyItem(at: copy, to: received)
                if corrupt, let handle = try? FileHandle(forUpdating: received) {
                    try? handle.seek(toOffset: 1000)
                    try? handle.write(contentsOf: Data([0xFF, 0x00, 0xFF]))
                    try? handle.close()
                }
                try? WatchInbox.stage(received, transfer: transfer, in: inbox.directory)
                try? FileManager.default.removeItem(at: received)
            }
            try? FileManager.default.removeItem(at: copy)
        }
        files = []
        if process { await inbox.process() }
    }

    func deliverReceipts(to outbox: WatchOutbox) async {
        for receipt in receipts { await outbox.receive(receipt) }
        receipts = []
    }

    func loseReceipts() { receipts = [] }
}

/// A Watch (its recording store and outbox) and a phone (its inbox and
/// capture queue), joined by fake WatchConnectivity. `restartWatch` and
/// `restartPhone` stand for a killed process: everything in memory is gone,
/// and new instances read the same directories.
struct RelayFixture {
    let dir = TempDir()
    let clock = TestClock()
    let link: FakeWatchConnectivity
    private(set) var recordings: RecordingStore
    private(set) var outbox: WatchOutbox
    let queue: CaptureQueue
    private(set) var inbox: WatchInbox
    let uploads = FakeUploads()
    let tone = SyntheticTone()

    init() {
        let root = dir.url.deletingLastPathComponent()
        link = FakeWatchConnectivity(wire: root.appendingPathComponent("wire"))
        recordings = RecordingStore(directory: root.appendingPathComponent("watch-recordings"), freeSpace: { 10_000_000_000 })
        outbox = WatchOutbox(directory: root.appendingPathComponent("outbox"), link: link, now: { [clock] in clock.now })
        queue = makeQueue(dir)
        inbox = WatchInbox(directory: root.appendingPathComponent("watch-inbox"), queue: queue, link: link)
    }

    func cleanup() { dir.cleanup() }

    mutating func restartWatch() {
        recordings = RecordingStore(directory: recordings.directory, freeSpace: { 10_000_000_000 })
        outbox = WatchOutbox(directory: outbox.directory, link: link, now: { [clock] in clock.now })
    }

    mutating func restartPhone() {
        inbox = WatchInbox(directory: inbox.directory, queue: queue, link: link)
    }

    /// Records mono, as the Watch does, from the stereo tone; stops unless told not to.
    func record(_ seconds: Double, stop: Bool = true, at offset: TimeInterval = 0) async throws -> CaptureIdentity {
        let identity = CaptureIdentity(capturedAt: baseDate.addingTimeInterval(offset), device: watchDevice,
                                       client: watchClient, context: nil)
        let file = try await recordings.begin(identity, sampleRate: SyntheticTone.sampleRate, channels: 1)
        try await recordings.markRecording(identity.id)
        file.append(tone.frames(from: 0, count: Int(seconds * SyntheticTone.sampleRate)))
        if stop { try await recordings.finish(identity.id, file: file) }
        return identity
    }

    /// What the Watch app does after Stop, at launch and on reconnect.
    @discardableResult
    func handOver() async -> [RecordingManifest] {
        await recordings.reconcile(into: outbox, device: watchDevice, client: watchClient)
    }

    func statuses() async -> [WatchRecordingStatus] { await outbox.list().map(\.status) }

    func files(_ directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
    }

    func captures() async throws -> [QueuedCapture] {
        try await queue.pending() + queue.rejected() + queue.delivered()
    }
}

@Suite struct WatchRelayTests {
    @Test func transferIsAcknowledgedThenReportedSent() async throws {
        let f = RelayFixture(); defer { f.cleanup() }
        let identity = try await f.record(2.5)
        #expect(await f.handOver().isEmpty)
        #expect(f.files(f.recordings.directory).isEmpty)
        let key = identity.sequenceKey
        #expect(f.files(f.outbox.directory) == [key + ".json", key + ".m4a"])
        #expect(await f.statuses() == [.waitingForPhone])
        #expect(await f.link.transfers == 1)
        let original = try Data(contentsOf: f.outbox.mediaURL(key))

        await f.link.deliverFiles(to: f.inbox)
        let item = try #require(try await f.queue.pending().first)
        // The Watch's identity, never the phone's, and the bytes the Watch made.
        #expect(item.id == identity.id && item.sequenceKey == key && item.capturedAt == identity.capturedAt)
        #expect(item.device == watchDevice && item.client == watchClient)
        #expect(item.recording == RecordingSummary(duration: 2.5, interruption: nil))
        #expect(try Data(contentsOf: try #require(f.queue.payloadURL(item))) == original)
        let media = try audioFormat(try #require(f.queue.payloadURL(item)))
        #expect(media.channels == 2 && abs(media.seconds - 2.5) < 0.01)
        #expect(f.files(f.inbox.directory) == [key + ".receipt"])

        let digest = try FileDigest.sha256(f.outbox.mediaURL(key)).hex
        #expect(await f.link.pendingReceipts == [WatchReceipt(.received, sequenceKey: key, sha256: digest)])
        await f.link.deliverReceipts(to: f.outbox)
        #expect(await f.statuses() == [.onPhone])

        // Not sent yet: nothing to report.
        await f.inbox.reportDeliveries()
        #expect(await f.link.pendingReceipts.isEmpty)
        #expect(await deliverAll(f.queue, f.uploads).delivered == 1)
        #expect(f.uploads.forms().first?.file("audio")?.data == original)
        await f.inbox.reportDeliveries()
        await f.inbox.reportDeliveries() // once each
        #expect(await f.link.pendingReceipts == [WatchReceipt(.delivered, sequenceKey: key, sha256: digest)])
        await f.link.deliverReceipts(to: f.outbox)
        #expect(await f.statuses() == [.sent])
        #expect(f.files(f.outbox.directory) == [key + ".json", key + ".m4a"]) // kept for the window
        #expect(await f.link.transfers == 1)
    }

    /// The phone confirms in the background: the Watch hears "Sent" without either app being opened.
    @Test func aBackgroundDeliveryOfAWatchRecordingIsReportedToTheWatch() async throws {
        let f = RelayFixture(); defer { f.cleanup() }
        let identity = try await f.record(1.5)
        await f.handOver()
        await f.link.deliverFiles(to: f.inbox)
        await f.link.deliverReceipts(to: f.outbox)
        let inbox = f.inbox
        let delivery = CaptureDelivery(queue: f.queue, session: f.uploads.session(),
                                       afterDelivery: { await inbox.reportDeliveries() })
        await f.uploads.attach { await delivery.handle($0) }
        await delivery.start()
        #expect(await f.link.pendingReceipts.isEmpty)
        // Relaunched in the background for the upload, before WatchConnectivity has activated.
        await f.link.setActivated(false)
        await f.uploads.finish(1)
        #expect(await f.link.pendingReceipts.isEmpty)
        await f.link.setActivated(true)
        await f.inbox.reportDeliveries() // what activation runs
        let digest = try FileDigest.sha256(f.outbox.mediaURL(identity.sequenceKey)).hex
        #expect(await f.link.pendingReceipts == [WatchReceipt(.delivered, sequenceKey: identity.sequenceKey, sha256: digest)])
        await f.link.deliverReceipts(to: f.outbox)
        #expect(await f.statuses() == [.sent])
        // The Watch's identity went to the service, not the phone's.
        let form = try #require(f.uploads.forms().first)
        #expect(form.field("deviceName") == watchDevice.name && form.field("client") == watchClient)
        #expect(form.field("capturedAt") == identity.capturedAt)
    }

    @Test func statusLabels() {
        #expect([WatchRecordingStatus.savedOnWatch, .waitingForPhone, .onPhone, .sent].map(\.label)
                == ["Saved on Watch", "Saved on Watch · waiting for iPhone", "On iPhone", "Sent"])
    }

    @Test func transferMetadataSurvivesPropertyLists() throws {
        let identity = CaptureIdentity(capturedAt: baseDate, device: watchDevice, client: watchClient, context: "works")
        let transfer = WatchTransfer(identity: identity, recording: RecordingSummary(duration: 3, interruption: "The microphone stopped."),
                                     location: nil, size: 10, sha256: String(repeating: "ab", count: 32))
        let plist = try PropertyListSerialization.data(fromPropertyList: transfer.metadata, format: .binary, options: 0)
        let back = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any]
        #expect(WatchTransfer(metadata: back) == transfer)
        let receipt = WatchReceipt(.delivered, sequenceKey: identity.sequenceKey, sha256: transfer.sha256)
        let receiptPlist = try PropertyListSerialization.data(fromPropertyList: receipt.userInfo, format: .binary, options: 0)
        #expect(WatchReceipt(userInfo: try PropertyListSerialization.propertyList(from: receiptPlist, format: nil) as? [String: Any]) == receipt)

        // A key that does not match its identity would name files on the phone: refused.
        let forged = try JSONSerialization.jsonObject(with: JSONEncoder().encode(transfer)) as! [String: Any]
        var bad = forged, badIdentity = forged["identity"] as! [String: Any]
        badIdentity["sequenceKey"] = "../../escape"
        bad["identity"] = badIdentity
        #expect(WatchTransfer(metadata: ["humanware.transfer": try JSONSerialization.data(withJSONObject: bad)]) == nil)
    }

    @Test func aTransferRefusedBeforeActivationIsSentOnActivation() async throws {
        let f = RelayFixture(); defer { f.cleanup() }
        await f.link.setActivated(false)
        _ = try await f.record(1)
        await f.handOver()
        #expect(await f.link.transfers == 0)
        #expect(await f.statuses() == [.waitingForPhone])
        await f.link.setActivated(true)
        await f.outbox.send() // activation completed
        #expect(await f.link.transfers == 1)
    }

    @Test func phoneAbsentKeepsEverythingWaiting() async throws {
        let f = RelayFixture(); defer { f.cleanup() }
        let identity = try await f.record(1)
        await f.handOver()
        for _ in 0..<5 {
            f.clock.advance(WatchOutbox.retention)
            await f.outbox.send() // relaunch or reconnect: the system still carries it
            await f.outbox.removeExpired()
        }
        #expect(await f.link.transfers == 1)
        #expect(await f.statuses() == [.waitingForPhone])
        #expect(await f.statuses().map(\.label) == ["Saved on Watch · waiting for iPhone"])
        #expect(f.files(f.outbox.directory) == [identity.sequenceKey + ".json", identity.sequenceKey + ".m4a"])
        #expect(try await f.captures().isEmpty)
    }

    @Test func digestMismatchIsNeitherAdoptedNorAcknowledged() async throws {
        let f = RelayFixture(); defer { f.cleanup() }
        let identity = try await f.record(1)
        await f.handOver()
        await f.link.deliverFiles(to: f.inbox, corrupt: true)
        #expect(try await f.captures().isEmpty)
        #expect(await f.link.pendingReceipts.isEmpty)
        #expect(f.files(f.inbox.directory).isEmpty)
        #expect(await f.statuses() == [.waitingForPhone])

        // The transfer left the system unacknowledged: sent again after the interval, not before.
        await f.outbox.send()
        #expect(await f.link.transfers == 1)
        f.clock.advance(WatchOutbox.resendInterval + 1)
        await f.outbox.send()
        #expect(await f.link.transfers == 2)
        await f.link.deliverFiles(to: f.inbox)
        await f.link.deliverReceipts(to: f.outbox)
        #expect(try await f.captures().map(\.id) == [identity.id])
        #expect(await f.statuses() == [.onPhone])
    }

    @Test func duplicateDeliveryIsOneCapture() async throws {
        let f = RelayFixture(); defer { f.cleanup() }
        let identity = try await f.record(1)
        await f.handOver()
        await f.link.deliverFiles(to: f.inbox, duplicate: true)
        #expect(try await f.captures().map(\.id) == [identity.id])
        #expect(await f.link.pendingReceipts.map(\.kind) == [.received, .received])
        await f.link.deliverReceipts(to: f.outbox)
        #expect(await f.statuses() == [.onPhone])
        #expect(f.files(f.inbox.directory) == [identity.sequenceKey + ".receipt"])
    }

    @Test func lostAcknowledgementIsRecoveredByResending() async throws {
        let f = RelayFixture(); defer { f.cleanup() }
        let identity = try await f.record(1)
        await f.handOver()
        await f.link.deliverFiles(to: f.inbox)
        await f.link.loseReceipts()
        #expect(await f.statuses() == [.waitingForPhone])

        f.clock.advance(WatchOutbox.resendInterval + 1)
        await f.outbox.send()
        #expect(await f.link.transfers == 2)
        await f.link.deliverFiles(to: f.inbox)
        await f.link.deliverReceipts(to: f.outbox)
        #expect(try await f.captures().map(\.id) == [identity.id])
        #expect(await f.statuses() == [.onPhone])
        // Once acknowledged, it is never sent again.
        f.clock.advance(WatchOutbox.resendInterval + 1)
        await f.outbox.send()
        #expect(await f.link.transfers == 2)
    }

    @Test func receiptForOtherBytesIsIgnored() async throws {
        let f = RelayFixture(); defer { f.cleanup() }
        let identity = try await f.record(1)
        await f.handOver()
        await f.outbox.receive(WatchReceipt(.received, sequenceKey: identity.sequenceKey, sha256: String(repeating: "0", count: 64)))
        #expect(await f.statuses() == [.waitingForPhone])
    }

    @Test func watchKilledBetweenTransferAndAcknowledgement() async throws {
        var f = RelayFixture(); defer { f.cleanup() }
        let identity = try await f.record(1.5, stop: false)
        f.restartWatch() // killed while recording
        #expect(await f.handOver().isEmpty) // the next launch recovers it and queues the transfer
        f.restartWatch() // killed before the phone answered
        await f.link.deliverFiles(to: f.inbox)
        await f.link.deliverReceipts(to: f.outbox)
        #expect(await f.statuses() == [.onPhone])
        let item = try #require(try await f.captures().first)
        #expect(item.id == identity.id && item.device == watchDevice && item.capturedAt == identity.capturedAt)
        #expect(item.recording == RecordingSummary(duration: 1.5, interruption: "The app stopped while recording."))
    }

    @Test func phoneKilledAfterStagingBeforeAdoption() async throws {
        var f = RelayFixture(); defer { f.cleanup() }
        let identity = try await f.record(1)
        await f.handOver()
        await f.link.deliverFiles(to: f.inbox, process: false) // the callback staged it, then the app died
        #expect(try await f.captures().isEmpty)
        f.restartPhone()
        await f.inbox.process() // the next launch
        #expect(try await f.captures().map(\.id) == [identity.id])
        await f.link.deliverReceipts(to: f.outbox)
        #expect(await f.statuses() == [.onPhone])
    }

    @Test func phoneKilledAfterAdoptionBeforeAcknowledgement() async throws {
        var f = RelayFixture(); defer { f.cleanup() }
        let identity = try await f.record(1)
        await f.handOver()
        await f.link.deliverFiles(to: f.inbox, process: false)
        // Adopted, and the app died before removing the staged file or acknowledging.
        let staged = try #require(f.files(f.inbox.directory).first { $0.hasSuffix(".transfer") })
        let transfer = try JSONDecoder().decode(WatchTransfer.self, from: Data(contentsOf: f.inbox.directory.appendingPathComponent(staged)))
        try await f.queue.adopt(transfer.identity, media: f.inbox.directory.appendingPathComponent(staged.replacingOccurrences(of: ".transfer", with: ".m4a")),
                                recording: transfer.recording, location: nil)
        f.restartPhone()
        await f.inbox.process()
        #expect(try await f.captures().map(\.id) == [identity.id])
        #expect(f.files(f.inbox.directory) == [identity.sequenceKey + ".receipt"])
        await f.link.deliverReceipts(to: f.outbox)
        #expect(await f.statuses() == [.onPhone])
    }

    @Test func originalIsRemovedOnlyAfterTheWindowFollowingAcknowledgement() async throws {
        let f = RelayFixture(); defer { f.cleanup() }
        let early = try await f.record(1)
        let late = try await f.record(1, at: 60)
        await f.handOver()
        await f.link.deliverFiles(to: f.inbox)
        // Only the first acknowledgement arrives.
        let receipts = await f.link.pendingReceipts
        await f.link.loseReceipts()
        await f.outbox.receive(try #require(receipts.first { $0.sequenceKey == early.sequenceKey }))

        f.clock.advance(WatchOutbox.retention - 1)
        await f.outbox.removeExpired()
        #expect(await f.outbox.list().map(\.id) == [early.sequenceKey, late.sequenceKey])
        f.clock.advance(2)
        await f.outbox.removeExpired()
        #expect(await f.outbox.list().map(\.id) == [late.sequenceKey])
        #expect(f.files(f.outbox.directory) == [late.sequenceKey + ".json", late.sequenceKey + ".m4a"])
        f.clock.advance(365 * 24 * 3600)
        await f.outbox.removeExpired()
        #expect(await f.statuses() == [.waitingForPhone])
    }

    @Test func phoneForgetsAWatchRecordingOnceTheQueueLetsItGo() async throws {
        let f = RelayFixture(); defer { f.cleanup() }
        let identity = try await f.record(1)
        await f.handOver()
        await f.link.deliverFiles(to: f.inbox)
        try await f.queue.discard(identity.id)
        await f.inbox.reportDeliveries()
        #expect(f.files(f.inbox.directory).isEmpty)
    }
}

extension CaptureQueueTests.KillTests {
    /// The Watch process is killed with SIGKILL after it queued the transfer
    /// and before the phone's acknowledgement; the phone then receives, and
    /// the relaunched Watch applies the acknowledgement.
    @Test(.timeLimit(.minutes(1))) func killWatchBetweenTransferAndAcknowledgement() async throws {
        let run = try HelperRun("transfer", seconds: 2)
        defer { run.cleanup() }
        _ = try await run.waitFor("transferred")
        run.kill()
        let root = run.directory.deletingLastPathComponent()
        let wire = root.appendingPathComponent("wire")
        let name = try #require(try FileManager.default.contentsOfDirectory(atPath: wire.path).first { $0.hasSuffix(".json") })
        let transfer = try JSONDecoder().decode(WatchTransfer.self, from: Data(contentsOf: wire.appendingPathComponent(name)))
        #expect((try? FileManager.default.contentsOfDirectory(atPath: run.directory.path)) == [])

        let dir = TempDir(); defer { dir.cleanup() }
        let queue = makeQueue(dir)
        let link = FakeWatchConnectivity(wire: root.appendingPathComponent("wire-phone"))
        let inbox = WatchInbox(directory: root.appendingPathComponent("watch-inbox"), queue: queue, link: link)
        try WatchInbox.stage(wire.appendingPathComponent(transfer.identity.sequenceKey + ".m4a"), transfer: transfer, in: inbox.directory)
        await inbox.process()
        let item = try #require(try await queue.pending().first)
        #expect(try await queue.pending().count == 1)
        #expect(item.id == transfer.identity.id && item.capturedAt == transfer.identity.capturedAt)
        #expect(item.device == CaptureDevice(name: "Kill Test Watch", model: "Apple Watch") && item.client == "watchos-kill-test")
        #expect(item.recording == RecordingSummary(duration: 2, interruption: nil))

        let outbox = WatchOutbox(directory: root.appendingPathComponent("outbox"), link: link)
        await link.deliverReceipts(to: outbox)
        #expect(await outbox.list().map(\.status) == [.onPhone])
    }
}
