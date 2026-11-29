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
public actor CaptureQueue {
    public typealias Sleeper = @Sendable (TimeInterval) async throws -> Void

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
        case .audio(let data, let fileName):
            payload = .audio(fileName: try Self.validName(fileName)); bytes = try Self.nonEmpty(data)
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
            context: draft.context, location: draft.location)
        try store.prepare()
        if let bytes, let file = record.payloadFile { try store.write(bytes, to: file) }
        try store.save(record)
        return record
    }

    /// Items still to be delivered, oldest first.
    public func pending() throws -> [QueuedCapture] {
        try store.records().filter { $0.state == .pending }
    }

    /// Items the service refused, oldest first; they no longer block the queue.
    public func rejected() throws -> [QueuedCapture] {
        try store.records().filter { $0.state != .pending }
    }

    /// Removes a record and its payload, normally a rejected item the owner dismissed.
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

            var payload: Data?
            if let file = head.payloadFile {
                do {
                    payload = try store.read(file)
                } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                    update(head) { $0.state = .rejected(reason: "payloadMissing", message: "The file for this capture is missing.") }
                    rejected += 1
                    continue
                } catch {
                    return finish(.transient(error.localizedDescription)) // e.g. protected data unavailable
                }
            }

            switch await client.deliver(head, payload: payload) {
            case .delivered:
                do {
                    try store.remove(head.recordFile)
                    if let file = head.payloadFile { try store.remove(file) }
                } catch {
                    return finish(.transient(error.localizedDescription)) // next pass re-sends; the service answers duplicate
                }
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
        #if os(iOS)
        attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
        #endif
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: attributes)
    }

    /// Writes to a hidden temp name, flushes, then renames into place.
    func write(_ data: Data, to name: String) throws {
        let temp = url(".tmp-\(UUID().uuidString)")
        var options: Data.WritingOptions = [.withoutOverwriting]
        #if os(iOS)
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

    /// Removes payloads with no record, and abandoned temp files, older than
    /// `cutoff`. A newer one may belong to an enqueue still in progress.
    func sweepOrphans(olderThan cutoff: Date) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        let present = Set(names)
        for name in names {
            let orphan = name.hasSuffix(".payload")
                && !present.contains(String(name.dropLast(".payload".count)) + ".json")
            guard orphan || name.hasPrefix(".tmp-") else { continue }
            let modified = (try? FileManager.default.attributesOfItem(atPath: url(name).path))?[.modificationDate] as? Date
            if let modified, modified < cutoff { try? remove(name) }
        }
    }
}
