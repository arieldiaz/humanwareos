import Foundation

/// The result of one `drain` pass.
public struct DrainResult: Sendable, Equatable {
    public enum Stop: Sendable, Equatable {
        /// No pending items remain.
        case empty
        /// The credential was refused; nothing was retried or changed.
        case unauthorized
        /// The head item failed transiently; later items wait behind it.
        case transient(String)
        /// Another process (or task) is draining this directory.
        case busy
    }

    public var delivered: Int
    public var rejected: Int
    public var remaining: Int
    public var stopped: Stop

    public init(delivered: Int, rejected: Int, remaining: Int, stopped: Stop) {
        self.delivered = delivered
        self.rejected = rejected
        self.remaining = remaining
        self.stopped = stopped
    }
}

/// A durable, ordered capture queue in one directory, safe to share between
/// processes (an iOS app, its share extension, and its App Intent all writing
/// one App Group directory).
///
/// Each capture is a JSON record named `<ms>-<uuid>.json`, with any bytes in
/// `<ms>-<uuid>.payload`. File names give the delivery order, so writers need
/// no shared counter; an advisory lock lets exactly one process drain.
///
/// The queue keeps the original after delivery: a delivered record stays,
/// with its payload, for `retention`, then both are removed. Nothing pending
/// or rejected is ever removed except by `discard`.
public actor CaptureQueue {
    public typealias Sleeper = @Sendable (TimeInterval) async throws -> Void

    /// How long an original stays on the device after the service confirmed it.
    public static let retention: TimeInterval = 30 * 24 * 3600

    private let store: CaptureStore
    private let client: CaptureClient
    private let device: CaptureDevice
    private let clientLabel: String
    private let policy: RetryPolicy
    private let sleep: Sleeper
    private let now: @Sendable () -> Date

    public init(directory: URL, client: CaptureClient, device: CaptureDevice, clientLabel: String,
                policy: RetryPolicy = .init(),
                sleep: @escaping Sleeper = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = CaptureStore(directory: directory)
        self.client = client
        self.device = device
        self.clientLabel = clientLabel
        self.policy = policy
        self.sleep = sleep
        self.now = now
    }

    /// Persists a capture and returns its record. When this returns, the
    /// capture survives a crash: the payload is written first, then the record,
    /// each atomically; the record's rename is the commit point.
    @discardableResult
    public func enqueue(_ draft: CaptureDraft) throws -> QueuedCapture {
        let id = UUID()
        let ms = CaptureTime.milliseconds(draft.capturedAt)
        let key = CaptureTime.sequencePrefix(milliseconds: ms) + "-" + id.uuidString.lowercased()
        let payload: CapturePayload
        var bytes: Data?
        switch draft.content {
        case .file(let data, let fileName):
            payload = .file(fileName: try Self.validName(fileName)); bytes = try Self.nonEmpty(data)
        case .dictation(let text):
            payload = .dictation(try Self.nonBlank(text))
        case .note(let text):
            payload = .note(try Self.nonBlank(text))
        case .link(let url):
            guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
                throw CaptureError.invalidDraft("Only http and https links can be captured.")
            }
            payload = .link(url)
        }
        let note = draft.note.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        let record = QueuedCapture(
            id: id, sequenceKey: key, capturedAt: CaptureTime.iso(milliseconds: ms), device: device,
            client: clientLabel, payload: payload,
            note: payload.kind == .file || payload.kind == .link ? note : nil,
            payloadFile: bytes == nil ? nil : key + ".payload",
            context: draft.context, location: draft.location, recording: nil)
        try store.prepare()
        if let bytes, let file = record.payloadFile { try store.write(bytes, to: file) }
        try store.save(record)
        return record
    }

    /// Takes ownership of a finished recording's media by hard link (a copy
    /// only if the file is on another volume), never through memory. The
    /// identity is the one fixed when recording started. The record's rename
    /// is the commit point; until then the recording store still owns the
    /// file, so a failure here leaves the recording where it was. Adopting the
    /// same recording twice returns the first record.
    @discardableResult
    public func adopt(_ identity: CaptureIdentity, media: URL, recording: RecordingSummary,
                      location: CaptureLocation?) throws -> QueuedCapture {
        try store.prepare()
        let key = identity.sequenceKey
        if let existing = try store.records().first(where: { $0.sequenceKey == key }) { return existing }
        guard (try? media.checkResourceIsReachable()) == true else { throw CocoaError(.fileReadNoSuchFile) }
        let record = QueuedCapture(
            id: identity.id, sequenceKey: key, capturedAt: identity.capturedAt, device: identity.device,
            client: identity.client, payload: .audio(fileName: "Capture.m4a"), note: nil, payloadFile: key + ".payload",
            context: identity.context, location: location, recording: recording)
        try store.link(media, as: key + ".payload")
        try store.save(record)
        return record
    }

    /// Whether a record with this key exists, readable or not.
    public func holds(sequenceKey key: String) -> Bool { store.exists(key + ".json") }

    /// The record with this key, if it is here and readable.
    public func record(sequenceKey key: String) -> QueuedCapture? {
        guard let data = try? store.read(key + ".json") else { return nil }
        return try? JSONDecoder().decode(QueuedCapture.self, from: data)
    }

    /// Where a record's bytes are, for playback.
    public nonisolated func payloadURL(_ item: QueuedCapture) -> URL? { item.payloadFile.map(store.url) }

    /// Items still to be delivered, oldest first.
    public func pending() throws -> [QueuedCapture] {
        try store.records().filter { $0.state == .pending }
    }

    /// Items the service refused, oldest first; they no longer block the queue.
    public func rejected() throws -> [QueuedCapture] {
        try store.records().filter { if case .rejected = $0.state { true } else { false } }
    }

    /// Items the service confirmed, kept as a backup until `retention` passes.
    public func delivered() throws -> [QueuedCapture] {
        try store.records().filter { if case .delivered = $0.state { true } else { false } }
    }

    /// Puts a refused item back in line, for the owner's explicit Retry.
    public func retry(_ id: UUID) throws {
        guard let record = try store.records().first(where: { $0.id == id }) else { throw CaptureError.notFound(id) }
        update(record) { $0.state = .pending; $0.attempts = 0; $0.lastError = nil }
    }

    /// Removes a record and its payload. Only an explicit owner action calls
    /// this; for an undelivered original the app asks first.
    public func discard(_ id: UUID) throws {
        guard let record = try store.records().first(where: { $0.id == id }) else {
            throw CaptureError.notFound(id)
        }
        try store.remove(record.recordFile)
        if let file = record.payloadFile { try store.remove(file) }
    }

    /// Delivers pending items oldest first until the queue is empty, the
    /// credential is refused, or the head item fails transiently.
    public func drain() async -> DrainResult {
        var delivered = 0, rejected = 0
        func finish(_ stop: DrainResult.Stop) -> DrainResult {
            let remaining = (try? store.records().filter { $0.state == .pending }.count) ?? 0
            return DrainResult(delivered: delivered, rejected: rejected, remaining: remaining, stopped: stop)
        }

        let lock: DrainLock
        do {
            try store.prepare()
            guard let acquired = try DrainLock(store.url(".drain.lock")) else { return finish(.busy) }
            lock = acquired
        } catch {
            return finish(.transient(error.localizedDescription))
        }
        defer { lock.release() }
        store.sweepOrphans(olderThan: now().addingTimeInterval(-3600))
        store.removeDelivered(before: now().addingTimeInterval(-Self.retention))

        while true {
            if Task.isCancelled { return finish(.transient("Cancelled")) }
            // Re-scan every time so items another process enqueued mid-drain go out in this pass.
            let head: QueuedCapture
            do {
                guard let first = try pending().first else { return finish(.empty) }
                head = first
            } catch {
                return finish(.transient(error.localizedDescription))
            }

            var payload: URL?
            if let file = head.payloadFile {
                guard store.exists(file) else {
                    update(head) { $0.state = .rejected(reason: "payloadMissing", message: "The file for this capture is missing.") }
                    rejected += 1
                    continue
                }
                payload = store.url(file)
            }

            switch await client.deliver(head, payloadFile: payload) {
            case .delivered(let captureId, _, _):
                // If this write fails the record stays pending; the next pass re-sends and the service answers duplicate.
                update(head) { $0.state = .delivered(at: now(), captureId: captureId); $0.lastError = nil }
                delivered += 1
            case .rejected(let reason, let message):
                update(head) { $0.state = .rejected(reason: reason, message: message) }
                rejected += 1
            case .unauthorized:
                return finish(.unauthorized)
            case .retry(let message):
                update(head) { $0.attempts += 1; $0.lastError = message }
                return finish(.transient(message))
            }
        }
    }

    /// Drains, backing off after transient failures, until the queue is
    /// empty, the credential is refused, another drainer is active, or the
    /// task is cancelled.
    public func run() async {
        while !Task.isCancelled {
            let result = await drain()
            guard case .transient = result.stopped else { return }
            let attempts = (try? pending().first?.attempts) ?? 1
            do {
                try await sleep(policy.delay(attempt: attempts, random: Double.random(in: 0...1)))
            } catch {
                return
            }
        }
    }

    /// Rewrites a record unless it was discarded meanwhile. A failed write
    /// leaves the old record, which is still correct, just less informative.
    private func update(_ record: QueuedCapture, _ change: (inout QueuedCapture) -> Void) {
        guard store.exists(record.recordFile) else { return }
        var copy = record
        change(&copy)
        try? store.save(copy)
    }

    private static func nonBlank(_ text: String) throws -> String {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CaptureError.invalidDraft("The capture is empty.")
        }
        return text
    }

    private static func nonEmpty(_ data: Data) throws -> Data {
        guard !data.isEmpty else { throw CaptureError.invalidDraft("The capture is empty.") }
        return data
    }

    private static func validName(_ name: String) throws -> String {
        try nonBlank(name)
    }
}

/// On the phone the queue is where a finished recording goes.
extension CaptureQueue: RecordingCustodian {
    public func takeCustody(of recording: RecordingManifest, media: URL) throws {
        try adopt(recording.identity, media: media,
                  recording: RecordingSummary(duration: recording.duration, interruption: recording.interruption),
                  location: recording.location)
    }
}

/// A non-blocking `flock` on a lock file. Closing the descriptor releases it,
/// including when the process dies.
private final class DrainLock: Sendable {
    private let fd: Int32

    /// Returns nil when another holder has the lock.
    init?(_ url: URL) throws {
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return nil
        }
        self.fd = fd
    }

    func release() { close(fd) }
}

/// File operations on the queue directory.
struct CaptureStore: Sendable {
    let directory: URL

    func url(_ name: String) -> URL { directory.appendingPathComponent(name, isDirectory: false) }

    func prepare() throws {
        guard !FileManager.default.fileExists(atPath: directory.path) else { return }
        var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        #if os(iOS) || os(watchOS)
        attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
        #endif
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: attributes)
        try Self.excludeFromBackup(directory)
    }

    /// Originals stay out of device backups until the owner decides otherwise.
    static func excludeFromBackup(_ directory: URL) throws {
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    /// Gives `source` a second name here, replacing a link left by an earlier
    /// attempt. Falls back to a file copy across volumes.
    func link(_ source: URL, as name: String) throws {
        try remove(name)
        let target = url(name)
        if Foundation.link(source.path, target.path) == 0 { return }
        guard errno == EXDEV else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let temp = url(".tmp-\(UUID().uuidString)")
        do {
            try FileManager.default.copyItem(at: source, to: temp)
            let handle = try FileHandle(forUpdating: temp)
            try handle.synchronize()
            try handle.close()
            guard rename(temp.path, target.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }

    /// Writes to a hidden temp name, flushes, then renames into place.
    func write(_ data: Data, to name: String) throws {
        let temp = url(".tmp-\(UUID().uuidString)")
        var options: Data.WritingOptions = [.withoutOverwriting]
        #if os(iOS) || os(watchOS)
        // Writable and readable while locked after the first unlock, so a
        // Lock Screen capture can be stored and sent.
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        do {
            try data.write(to: temp, options: options)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
            let handle = try FileHandle(forWritingTo: temp)
            try handle.synchronize()
            try handle.close()
            guard rename(temp.path, url(name).path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }

    func save(_ record: QueuedCapture) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try write(try encoder.encode(record), to: record.recordFile)
    }

    func read(_ name: String) throws -> Data { try Data(contentsOf: url(name)) }

    func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: url(name).path) }

    func remove(_ name: String) throws {
        do {
            try FileManager.default.removeItem(at: url(name))
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // Already gone: removal is idempotent.
        }
    }

    /// Every readable record, in delivery order. Unreadable or corrupt
    /// records are skipped and left in place.
    func records() throws -> [QueuedCapture] {
        try prepare()
        let decoder = JSONDecoder()
        return try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }
            .sorted()
            .compactMap { name in
                guard let data = try? read(name),
                      let record = try? decoder.decode(QueuedCapture.self, from: data),
                      record.recordFile == name else { return nil }
                return record
            }
    }

    /// Removes abandoned temp files older than `cutoff` (a newer one may
    /// belong to a write in progress), and payloads with no record only when
    /// another name for the same file exists: such a payload is the link left
    /// by an adoption that did not commit, and the recording store still has
    /// the recording. A payload that is the only copy of its bytes is never
    /// removed, so recoverable audio cannot be swept.
    func sweepOrphans(olderThan cutoff: Date) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        let present = Set(names)
        for name in names {
            let attributes = try? FileManager.default.attributesOfItem(atPath: url(name).path)
            guard let modified = attributes?[.modificationDate] as? Date, modified < cutoff else { continue }
            if name.hasPrefix(".tmp-") {
                try? remove(name)
            } else if name.hasSuffix(".payload"), !present.contains(String(name.dropLast(".payload".count)) + ".json"),
                      let links = attributes?[.referenceCount] as? Int, links > 1 {
                try? remove(name)
            }
        }
    }

    /// Removes delivered records, and their payloads, confirmed before `cutoff`.
    func removeDelivered(before cutoff: Date) {
        for record in (try? records()) ?? [] {
            guard case .delivered(let at, _) = record.state, at < cutoff else { continue }
            // Payload first, record last: a crash between leaves a record whose payload is gone, which the next pass removes.
            if let file = record.payloadFile { try? remove(file) }
            try? remove(record.recordFile)
        }
    }
}
