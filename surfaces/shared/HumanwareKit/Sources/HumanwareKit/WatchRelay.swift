import CryptoKit
import Foundation

// Watch → paired iPhone → capture queue. The Watch's `WatchOutbox` keeps each
// recording's M4A and sends it with WatchConnectivity's background file
// transfer; the phone's `WatchInbox` verifies the bytes, adopts them into the
// capture queue with the Watch's identity, and only then acknowledges. The
// Watch keeps its original until that acknowledgement, and for `retention`
// after. WatchConnectivity sits behind two small protocols so all of this is
// tested on macOS, where the framework does not exist.

/// Where a Watch recording is, as the Watch shows it.
public enum WatchRecordingStatus: Sendable, Equatable {
    /// In the Watch's recording store, not yet prepared for the phone.
    case savedOnWatch
    /// Prepared and queued for the phone, which has not confirmed it.
    case waitingForPhone
    /// The phone confirmed it holds these exact bytes in its capture queue.
    case onPhone
    /// The phone reported that the service confirmed it.
    case sent

    public var label: String {
        switch self {
        case .savedOnWatch: "Saved on Watch"
        case .waitingForPhone: "Saved on Watch · waiting for iPhone"
        case .onPhone: "On iPhone"
        case .sent: "Sent"
        }
    }
}

/// What travels with a recording's M4A from the Watch to the phone, as the
/// metadata of a WatchConnectivity file transfer.
public struct WatchTransfer: Codable, Sendable, Equatable {
    /// Fixed when recording started on the Watch; the phone never replaces it.
    public let identity: CaptureIdentity
    public let recording: RecordingSummary
    public let location: CaptureLocation?
    public let size: Int64
    /// SHA-256 of the M4A, lowercase hex.
    public let sha256: String

    public init(identity: CaptureIdentity, recording: RecordingSummary, location: CaptureLocation?, size: Int64, sha256: String) {
        self.identity = identity
        self.recording = recording
        self.location = location
        self.size = size
        self.sha256 = sha256
    }

    private static let key = "humanware.transfer"

    /// Property-list metadata for `WCSession.transferFile(_:metadata:)`.
    public var metadata: [String: Any] { [Self.key: (try? JSONEncoder().encode(self)) ?? Data()] }

    public init?(metadata: [String: Any]?) {
        guard let data = metadata?[Self.key] as? Data,
              let value = try? JSONDecoder().decode(Self.self, from: data), value.isWellFormed else { return nil }
        self = value
    }

    /// The key names files on the phone, so it must be exactly what the Watch would have made.
    var isWellFormed: Bool {
        guard let rebuilt = CaptureIdentity(sequenceKey: identity.sequenceKey, device: identity.device, client: identity.client)
        else { return false }
        return rebuilt.id == identity.id && rebuilt.capturedAt == identity.capturedAt && size > 0
            && sha256.count == 64 && sha256.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }
}

/// The phone's answer, sent with `WCSession.transferUserInfo`, which the
/// system queues durably and delivers once the Watch app runs.
public struct WatchReceipt: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        /// The phone's capture queue holds these bytes.
        case received
        /// The service confirmed the capture.
        case delivered
    }

    public let kind: Kind
    public let sequenceKey: String
    public let sha256: String

    public init(_ kind: Kind, sequenceKey: String, sha256: String) {
        self.kind = kind
        self.sequenceKey = sequenceKey
        self.sha256 = sha256
    }

    private static let key = "humanware.receipt"

    public var userInfo: [String: Any] { [Self.key: (try? JSONEncoder().encode(self)) ?? Data()] }

    public init?(userInfo: [String: Any]?) {
        guard let data = userInfo?[Self.key] as? Data, let value = try? JSONDecoder().decode(Self.self, from: data)
        else { return nil }
        self = value
    }
}

/// The Watch's side of WatchConnectivity.
public protocol WatchFileLink: Sendable {
    /// Queues the file for background transfer and returns whether the system
    /// took it (it cannot before the session is activated). Queued, not delivered.
    func transfer(_ file: URL, _ transfer: WatchTransfer) async -> Bool
    /// Keys of transfers the system is still carrying (`outstandingFileTransfers`).
    func outstanding() async -> Set<String>
}

/// The phone's side of WatchConnectivity.
public protocol WatchReceiptLink: Sendable {
    /// Queues a receipt on a durable channel (`transferUserInfo`), not a
    /// reachable-only message, and returns whether the system took it (it
    /// cannot before the session is activated, as at a background launch).
    @discardableResult
    func send(_ receipt: WatchReceipt) async -> Bool
}

enum FileDigest {
    /// Size and SHA-256 of a file, read in 1 MB pieces.
    static func sha256(_ url: URL) throws -> (size: Int64, hex: String) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var size: Int64 = 0
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
            size += Int64(chunk.count)
        }
        return (size, hasher.finalize().map { String(format: "%02x", $0) }.joined())
    }
}

/// On the Watch: the recordings handed over by the `RecordingStore`, each as
/// `<key>.m4a` (the same file, by hard link) and `<key>.json`, the commit
/// point. An original stays until the phone acknowledges its exact digest,
/// then for `retention`; nothing unacknowledged is ever removed automatically.
public actor WatchOutbox: RecordingCustodian {
    /// How long an original stays on the Watch after the phone took custody.
    /// Short, because the Watch has little storage and the phone keeps its
    /// own copy for 30 days after the service confirms it.
    public static let retention: TimeInterval = 7 * 24 * 3600
    /// A transfer that left the system's queue without an acknowledgement is
    /// sent again on the next launch or reconnect, but not sooner than this, so
    /// a flapping connection does not send the same file over and over.
    public static let resendInterval: TimeInterval = 10 * 60

    public struct Item: Codable, Sendable, Equatable, Identifiable {
        public let transfer: WatchTransfer
        public var lastSent: Date?
        /// When the phone acknowledged custody; the retention window starts here.
        public var receivedAt: Date?
        public var deliveredAt: Date?

        public var id: String { transfer.identity.sequenceKey }
        public var status: WatchRecordingStatus {
            deliveredAt != nil ? .sent : receivedAt != nil ? .onPhone : .waitingForPhone
        }
    }

    public nonisolated let directory: URL
    private let store: CaptureStore
    private let link: any WatchFileLink
    private let now: @Sendable () -> Date
    private var sending = false

    public init(directory: URL, link: any WatchFileLink, now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        store = CaptureStore(directory: directory)
        self.link = link
        self.now = now
    }

    public nonisolated func mediaURL(_ key: String) -> URL { directory.appendingPathComponent(key + ".m4a", isDirectory: false) }

    public func holds(sequenceKey key: String) -> Bool { store.exists(key + ".json") }

    /// Hashes the M4A, links it here, commits the record, then queues the transfer.
    public func takeCustody(of recording: RecordingManifest, media: URL) async throws {
        let key = recording.identity.sequenceKey
        guard !holds(sequenceKey: key) else { return }
        try store.prepare()
        let digest = try FileDigest.sha256(media)
        let transfer = WatchTransfer(identity: recording.identity,
                                     recording: RecordingSummary(duration: recording.duration, interruption: recording.interruption),
                                     location: recording.location, size: digest.size, sha256: digest.hex)
        try store.link(media, as: key + ".m4a")
        try save(Item(transfer: transfer))
        await send()
    }

    /// Everything here, oldest first.
    public func list() -> [Item] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.sorted().compactMap { read(String($0.dropLast(5))) }
    }

    /// Queues every recording the phone has not acknowledged and the system is
    /// not already carrying. Run at launch, when the session activates, and
    /// when the phone becomes reachable.
    public func send() async {
        guard !sending else { return }
        sending = true
        defer { sending = false }
        let outstanding = await link.outstanding()
        for var item in list() where item.receivedAt == nil && !outstanding.contains(item.id) {
            if let last = item.lastSent, now().timeIntervalSince(last) < Self.resendInterval { continue }
            guard await link.transfer(mediaURL(item.id), item.transfer) else { continue }
            item.lastSent = now()
            try? save(item)
        }
    }

    /// Applies a receipt. One for other bytes than the Watch's is ignored: the
    /// phone does not hold this recording.
    public func receive(_ receipt: WatchReceipt) {
        guard var item = read(receipt.sequenceKey), item.transfer.sha256 == receipt.sha256 else { return }
        let at = now()
        if item.receivedAt == nil { item.receivedAt = at }
        if receipt.kind == .delivered, item.deliveredAt == nil { item.deliveredAt = at }
        try? save(item)
    }

    /// Removes originals the phone took custody of more than `retention` ago,
    /// and temporary files from a write that never finished.
    public func removeExpired() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(".tmp-") { try? store.remove(name) }
        for item in list() {
            guard let at = item.receivedAt, now().timeIntervalSince(at) > Self.retention else { continue }
            try? store.remove(item.id + ".m4a")
            try? store.remove(item.id + ".json")
        }
    }

    private func read(_ key: String) -> Item? {
        guard let data = try? store.read(key + ".json"), let item = try? JSONDecoder().decode(Item.self, from: data),
              item.id == key else { return nil }
        return item
    }

    private func save(_ item: Item) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try store.write(encoder.encode(item), to: item.id + ".json")
    }
}

/// On the phone: recordings arriving from the Watch. A received file is
/// staged here synchronously in the delegate callback (`stage`), then
/// verified, adopted into the capture queue with the Watch's identity, and
/// only then acknowledged (`process`). A ledger entry per Watch recording,
/// `<key>.receipt`, remembers its digest until the queue lets it go, so the
/// phone can tell the Watch once the service confirms it.
public actor WatchInbox {
    struct Entry: Codable, Equatable {
        var sha256: String
        var deliveryReported: Bool
    }

    enum Outcome { case acknowledge(WatchReceipt), refuse, retry }

    public nonisolated let directory: URL
    private let store: CaptureStore
    private let queue: CaptureQueue
    private let link: any WatchReceiptLink
    private var processing = false
    private var processAgain = false

    public init(directory: URL, queue: CaptureQueue, link: any WatchReceiptLink) {
        self.directory = directory
        store = CaptureStore(directory: directory)
        self.queue = queue
        self.link = link
    }

    /// Moves a received file in. WatchConnectivity deletes it when the
    /// delegate callback returns, so this is synchronous. The file is moved to
    /// `incoming-<token>.m4a`, then its transfer is written beside it as
    /// `incoming-<token>.transfer`, the commit point. If this throws nothing is
    /// acknowledged and the Watch sends the file again.
    public nonisolated static func stage(_ file: URL, transfer: WatchTransfer, in directory: URL) throws {
        guard transfer.isWellFormed else { throw CocoaError(.fileReadCorruptFile) }
        let store = CaptureStore(directory: directory)
        try store.prepare()
        let token = "incoming-" + UUID().uuidString.lowercased()
        try FileManager.default.moveItem(at: file, to: store.url(token + ".m4a"))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            try store.write(encoder.encode(transfer), to: token + ".transfer")
        } catch {
            try? store.remove(token + ".m4a")
            throw error
        }
    }

    /// Verifies, adopts and acknowledges everything staged. Run after a file
    /// is staged, at launch, and when the app comes forward.
    public func process() async {
        if processing { processAgain = true; return }
        processing = true
        defer { processing = false }
        repeat {
            processAgain = false
            await processStaged()
        } while processAgain
    }

    private func processStaged() async {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names.sorted() where name.hasPrefix("incoming-") && name.hasSuffix(".transfer") {
            let token = String(name.dropLast(".transfer".count))
            let outcome: Outcome
            if let data = try? store.read(name), let transfer = try? JSONDecoder().decode(WatchTransfer.self, from: data) {
                outcome = await accept(transfer, media: store.url(token + ".m4a"))
            } else {
                outcome = .refuse
            }
            if case .retry = outcome { continue }
            try? store.remove(token + ".m4a")
            try? store.remove(name)
            if case .acknowledge(let receipt) = outcome { await link.send(receipt) }
        }
        // A file moved in by a stage that never committed. Any stage in progress finishes within moments.
        let cutoff = Date().addingTimeInterval(-3600)
        for name in names where name.hasPrefix(".tmp-")
            || (name.hasPrefix("incoming-") && name.hasSuffix(".m4a") && !names.contains(String(name.dropLast(4)) + ".transfer")) {
            let modified = (try? FileManager.default.attributesOfItem(atPath: store.url(name).path))?[.modificationDate] as? Date
            if let modified, modified < cutoff { try? store.remove(name) }
        }
    }

    /// Tells the Watch, once each, about its recordings the service confirmed,
    /// and forgets recordings the queue no longer holds.
    public func reportDeliveries() async {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names.sorted() where name.hasSuffix(".receipt") && !name.hasPrefix(".") {
            let key = String(name.dropLast(".receipt".count))
            guard var entry = entry(key) else { continue }
            guard let record = await queue.record(sequenceKey: key) else {
                if !(await queue.holds(sequenceKey: key)) { try? store.remove(name) }
                continue
            }
            guard case .delivered = record.state, !entry.deliveryReported else { continue }
            // Not taken (the session is not activated yet): tried again on the next report, as activation runs one.
            guard await link.send(WatchReceipt(.delivered, sequenceKey: key, sha256: entry.sha256)) else { continue }
            entry.deliveryReported = true
            try? save(entry, key)
        }
    }

    private func accept(_ transfer: WatchTransfer, media: URL) async -> Outcome {
        guard transfer.isWellFormed, let digest = try? FileDigest.sha256(media),
              digest.size == transfer.size, digest.hex == transfer.sha256 else { return .refuse }
        let key = transfer.identity.sequenceKey
        if let held = await queue.record(sequenceKey: key) {
            // Already here: acknowledge only the same bytes, and never take a second copy.
            guard let payload = queue.payloadURL(held), (try? FileDigest.sha256(payload).hex) == transfer.sha256 else {
                return .refuse
            }
        } else {
            do {
                try await queue.adopt(transfer.identity, media: media, recording: transfer.recording, location: transfer.location)
            } catch {
                return .retry
            }
        }
        if entry(key) == nil {
            do { try save(Entry(sha256: transfer.sha256, deliveryReported: false), key) } catch { return .retry }
        }
        return .acknowledge(WatchReceipt(.received, sequenceKey: key, sha256: transfer.sha256))
    }

    private func entry(_ key: String) -> Entry? {
        (try? store.read(key + ".receipt")).flatMap { try? JSONDecoder().decode(Entry.self, from: $0) }
    }

    private func save(_ entry: Entry, _ key: String) throws {
        try store.write(JSONEncoder().encode(entry), to: key + ".receipt")
    }
}
