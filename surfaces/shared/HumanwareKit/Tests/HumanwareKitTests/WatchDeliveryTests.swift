import Foundation
import SyntheticAudio
import Testing
@testable import HumanwareKit

let watchDevice = CaptureDevice(name: "Test Watch", model: "Apple Watch")
let watchClient = "watchos/1.0 (12)"
let phoneCredential = DeviceCredential(device: "iphone", clientId: "test-id", clientSecret: "test-secret",
                                       host: "capture.example.com")

/// One Watch: its recording store, its Keychain (in memory), and its
/// delivery over the session the fake system holds. `relaunch` stands for a
/// new process: nothing in memory survives; the files, the Keychain and the
/// system's tasks do.
struct WatchFixture {
    let dir = TempDir()
    let uploads = FakeUploads()
    let keychain: MemoryCredentialStore
    let tone = SyntheticTone()
    private(set) var recordings: RecordingStore
    private(set) var watch: WatchDelivery

    var root: URL { dir.url.deletingLastPathComponent() }

    init(credential: DeviceCredential? = phoneCredential) {
        keychain = MemoryCredentialStore(credential)
        (recordings, watch) = Self.process(dir.url.deletingLastPathComponent(), keychain, uploads)
    }

    private static func process(_ root: URL, _ keychain: MemoryCredentialStore,
                                _ uploads: FakeUploads) -> (RecordingStore, WatchDelivery) {
        let recordings = RecordingStore(directory: root.appendingPathComponent("recordings"), freeSpace: { 10_000_000_000 })
        let watch = WatchDelivery(directory: root, recordings: recordings, endpoint: testEndpoint, credentials: keychain,
                                  session: uploads.session("watch"), device: watchDevice, client: watchClient,
                                  now: { baseDate })
        return (recordings, watch)
    }

    /// What launch does: the session is created (its stored events arrive), then hand-over.
    func launch() async {
        let watch = watch
        await uploads.attach("watch") { await watch.handle($0) }
    }

    mutating func relaunch() async {
        uploads.detach("watch")
        (recordings, watch) = Self.process(root, keychain, uploads)
        await launch()
    }

    func cleanup() { dir.cleanup() }

    /// Records mono, as the Watch does, and stops.
    @discardableResult
    func record(_ seconds: Double, at offset: TimeInterval = 0) async throws -> CaptureIdentity {
        let identity = CaptureIdentity(capturedAt: baseDate.addingTimeInterval(offset), device: watchDevice,
                                       client: watchClient, context: nil)
        let file = try await recordings.begin(identity, sampleRate: SyntheticTone.sampleRate, channels: 1)
        try await recordings.markRecording(identity.id)
        file.append(tone.frames(from: 0, count: Int(seconds * SyntheticTone.sampleRate)))
        try await recordings.finish(identity.id, file: file)
        return identity
    }

    func states() async -> [RecordingRow.State] { await watch.status().rows.map(\.state) }

    func files(_ name: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(name).path)) ?? []).sorted()
    }
}

/// The context as WatchConnectivity carries it: a property list.
func overWatchConnectivity(_ update: WatchCredentialUpdate) throws -> WatchCredentialUpdate? {
    let plist = try PropertyListSerialization.data(fromPropertyList: update.applicationContext, format: .binary, options: 0)
    return WatchCredentialUpdate(applicationContext: try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any])
}

@Suite struct WatchDeliveryTests {
    @Test func aWatchRecordingIsQueuedAndUploadedWithTheWatchsIdentity() async throws {
        let f = WatchFixture(); defer { f.cleanup() }
        await f.launch()
        let identity = try await f.record(2.5)
        let result = await f.watch.handOver()
        #expect(result.started == 1 && !result.unauthorized)
        #expect(f.files("recordings").isEmpty)

        let upload = try #require(f.uploads.uploads.first)
        #expect(upload.request.url == testEndpoint)
        #expect(upload.request.value(forHTTPHeaderField: "CF-Access-Client-Id") == "test-id")
        #expect(upload.request.value(forHTTPHeaderField: "CF-Access-Client-Secret") == "test-secret")
        let form = try #require(f.uploads.forms().first)
        // The Watch's identity, never the phone's.
        #expect(form.field("deviceName") == watchDevice.name && form.field("deviceModel") == watchDevice.model)
        #expect(form.field("client") == watchClient && form.field("capturedAt") == identity.capturedAt)
        let item = try #require(try await f.watch.queue.pending().first)
        #expect(item.id == identity.id && item.recording?.duration == 2.5)
        let payload = try #require(f.watch.queue.payloadURL(item))
        let media = try audioFormat(payload)
        #expect(media.channels == 2 && abs(media.seconds - 2.5) < 0.01)
        let sent = try Data(contentsOf: payload)
        #expect(form.file("audio")?.data == sent)
        #expect(await f.states() == [.waiting(nil)])
        #expect(await f.watch.status().notice == nil)

        await f.uploads.finish(1)
        #expect(await f.states() == [.sent])
        #expect(f.uploads.uploads.count == 1)
    }

    @Test func noCredentialKeepsEverythingAndSaysWhy() async throws {
        let f = WatchFixture(credential: nil); defer { f.cleanup() }
        await f.launch()
        try await f.record(1, at: 0)
        try await f.record(1, at: 5)
        let result = await f.watch.handOver(now: true)
        #expect(result.started == 0 && result.pending == 2 && result.unauthorized)
        #expect(f.uploads.uploads.isEmpty)
        let status = await f.watch.status()
        #expect(status.rows.map(\.state) == [.waiting(nil), .waiting(nil)])
        #expect(status.rows.allSatisfy { $0.audio.map { FileManager.default.fileExists(atPath: $0.path) } == true })
        #expect(status.notice == "This Watch is not enrolled. Open the iPhone app once near this Watch to send.")
    }

    @Test func aCredentialArrivingStartsDelivery() async throws {
        let f = WatchFixture(credential: nil); defer { f.cleanup() }
        await f.launch()
        try await f.record(1)
        await f.watch.handOver()
        #expect(f.uploads.uploads.isEmpty)

        // The phone, enrolled, sends what it holds.
        let phone = MemoryCredentialStore(phoneCredential)
        let update = try #require(try overWatchConnectivity(WatchCredentialUpdate(current: phone)))
        try await f.watch.receive(update)
        #expect(f.keychain.load() == phoneCredential)
        #expect(f.uploads.uploads.count == 1)
        #expect(f.uploads.uploads.first?.request.value(forHTTPHeaderField: "CF-Access-Client-Id") == "test-id")
        #expect(await f.watch.status().notice == nil)
        // The same context again (the system re-delivers it at activation): nothing new.
        try await f.watch.receive(update)
        #expect(f.uploads.uploads.count == 1)
    }

    @Test func unenrollingTheIPhoneRemovesTheWatchsCredential() async throws {
        let f = WatchFixture(); defer { f.cleanup() }
        await f.launch()
        let phone = MemoryCredentialStore(phoneCredential)
        phone.remove() // the owner unenrolls the iPhone
        let update = try #require(try overWatchConnectivity(WatchCredentialUpdate(current: phone)))
        #expect(update.credential == nil)
        try await f.watch.receive(update)
        #expect(f.keychain.load() == nil)

        try await f.record(1)
        #expect(await f.watch.handOver(now: true).started == 0)
        #expect(f.uploads.uploads.isEmpty)
        #expect(await f.watch.status().notice == WatchDelivery.notEnrolled)
    }

    @Test func aRefusedKeyIsNamedAndTriedAgainWhenTheOwnerIsBack() async throws {
        let f = WatchFixture(); defer { f.cleanup() }
        f.uploads.script([.http(403, "")])
        await f.launch()
        try await f.record(1)
        await f.watch.handOver()
        await f.uploads.finish(1)
        #expect(await f.states() == [.waiting(nil)])
        #expect(await f.watch.status().notice
                == "Your inbox refused this Watch's key. Open the iPhone app near this Watch, and enroll the iPhone again if it asks.")
        #expect(await f.watch.handOver().started == 0)
        #expect(await f.watch.handOver(now: true).started == 1) // the app came forward
        #expect(await f.watch.status().notice == nil)
    }

    @Test func completionsAreRecordedAfterARelaunch() async throws {
        var f = WatchFixture(); defer { f.cleanup() }
        await f.launch()
        let identity = try await f.record(1)
        await f.watch.handOver()
        // Suspended, then ended by the system; the upload goes on without it.
        f.uploads.detach("watch")
        await f.uploads.finish(1)
        #expect(await f.states() == [.waiting(nil)], "nothing is recorded while no process listens")

        await f.relaunch() // watchOS relaunches the app in the background for the session's events
        #expect(await f.states() == [.sent])
        #expect(try await f.watch.queue.delivered().map(\.id) == [identity.id])
        await f.watch.handOver()
        #expect(f.uploads.uploads.count == 1)
    }

    /// The previous build's outbox, as it wrote it.
    struct EarlierOutboxItem: Encodable {
        struct Transfer: Encodable {
            let identity: CaptureIdentity
            let recording: RecordingSummary
            let location: CaptureLocation?
            let size: Int64
            let sha256: String
        }
        let transfer: Transfer
        var lastSent: Date?
        var receivedAt: Date?
        var deliveredAt: Date?

        @discardableResult
        static func write(_ bytes: Data, at offset: TimeInterval, receivedAt: Date?, in outbox: URL,
                          as earlier: CaptureIdentity? = nil) throws -> CaptureIdentity {
            let identity = earlier ?? CaptureIdentity(capturedAt: baseDate.addingTimeInterval(offset), device: watchDevice,
                                                      client: "watchos/0.2.8 (1)", context: nil)
            let item = EarlierOutboxItem(transfer: Transfer(identity: identity, recording: RecordingSummary(duration: 3, interruption: nil),
                                                            location: nil, size: Int64(bytes.count), sha256: String(repeating: "ab", count: 32)),
                                         lastSent: baseDate, receivedAt: receivedAt)
            try FileManager.default.createDirectory(at: outbox, withIntermediateDirectories: true)
            try bytes.write(to: outbox.appendingPathComponent(identity.sequenceKey + ".m4a"))
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(item).write(to: outbox.appendingPathComponent(identity.sequenceKey + ".json"))
            return identity
        }
    }

    @Test func aRecordingLeftInTheEarlierOutboxIsAdoptedOnceAndSent() async throws {
        var f = WatchFixture(); defer { f.cleanup() }
        let outbox = f.root.appendingPathComponent("outbox")
        let waiting = Data(repeating: 7, count: 4096)
        let unacknowledged = try EarlierOutboxItem.write(waiting, at: 0, receivedAt: nil, in: outbox)
        try EarlierOutboxItem.write(Data(repeating: 8, count: 4096), at: 10, receivedAt: baseDate, in: outbox) // the phone took it

        await f.launch()
        #expect(await f.watch.handOver().started == 1)
        let form = try #require(f.uploads.forms().first)
        #expect(form.field("capturedAt") == unacknowledged.capturedAt && form.field("client") == "watchos/0.2.8 (1)")
        #expect(form.file("audio")?.data == waiting)
        #expect(!FileManager.default.fileExists(atPath: outbox.path), "the outbox is emptied, then removed")

        // A pass cut short after adoption leaves the outbox copy: the next launch removes it without a second capture.
        try EarlierOutboxItem.write(waiting, at: 0, receivedAt: nil, in: outbox, as: unacknowledged)
        await f.relaunch()
        await f.watch.handOver()
        #expect(try await f.watch.queue.pending().map(\.id) == [unacknowledged.id])
        #expect(f.uploads.uploads.count == 1)
        #expect(!FileManager.default.fileExists(atPath: outbox.path))
        await f.uploads.finish(1)
        #expect(await f.states() == [.sent])
    }

    @Test func anUnreadableOutboxRecordIsLeftAlone() async throws {
        let f = WatchFixture(); defer { f.cleanup() }
        let outbox = f.root.appendingPathComponent("outbox")
        try FileManager.default.createDirectory(at: outbox, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: outbox.appendingPathComponent("001793030592345-x.json"))
        try Data(repeating: 1, count: 10).write(to: outbox.appendingPathComponent("001793030592345-x.m4a"))
        await f.launch()
        await f.watch.handOver()
        #expect(f.files("outbox") == ["001793030592345-x.json", "001793030592345-x.m4a"])
        #expect(f.uploads.uploads.isEmpty)
    }

    /// The words the iPhone's Capture screen and the Watch both show.
    @Test func recordingStateLabels() {
        let states: [RecordingRow.State] = [.saved, .problem("The audio for this recording is missing."), .waiting(nil),
                                            .waiting("The Internet connection appears to be offline."), .refused("Too big"), .sent]
        #expect(states.map(\.label) == [
            "Saved on this device · preparing to send",
            "Saved on this device · not sent yet: The audio for this recording is missing.",
            "Saved on this device · waiting to send",
            "Saved on this device · waiting to send (The Internet connection appears to be offline.)",
            "Not sent: Too big",
            "Sent · kept here for 30 days",
        ])
    }
}
