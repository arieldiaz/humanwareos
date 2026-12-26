import Foundation

/// Where the queue stands after a dispatch.
public struct DispatchResult: Sendable, Equatable {
    /// Uploads handed to the session in this pass.
    public var started: Int
    /// Items with an upload the system is carrying, or waiting out a retry's backoff.
    public var uploading: Int
    /// Items not yet confirmed or refused, including those uploading.
    public var pending: Int
    /// No credential on this device, or the service refused it: nothing more
    /// is sent until the owner is back (`dispatch(now: true)`).
    public var unauthorized: Bool
    /// Why nothing could be sent at all, when that is the case (for example
    /// storage still locked after a restart).
    public var problem: String?

    public init(started: Int, uploading: Int, pending: Int, unauthorized: Bool, problem: String? = nil) {
        self.started = started
        self.uploading = uploading
        self.pending = pending
        self.unauthorized = unauthorized
        self.problem = problem
    }
}

/// A durable capture queue in one directory, safe to share between processes
/// (an iOS app, its share extension, and its App Intents all writing one App
/// Group directory).
///
/// Each capture is a JSON record named `<ms>-<uuid>.json`, with any bytes in
/// `<ms>-<uuid>.payload`. File names give the order, so writers need no shared
/// counter.
///
/// Delivery goes through an `UploadSession` (a background `URLSession` in
/// production). Handing an item to the session writes its multipart body to
/// `uploads/` and records a claim (session, task, body) in the item; an item
/// with a claim is never handed to another task, by this process or any other,
/// until the claim's task has finished or is known to be gone. Every claim and
/// release happens under one advisory lock, never across an `await`. Up to
/// `maximumUploads` items travel at once, oldest first, so a long recording
/// does not hold back a note behind it; each retries on its own backoff.
///
/// The queue keeps the original after delivery: a delivered record stays,
/// with its payload, for `retention`, then both are removed. Nothing pending
/// or rejected is ever removed except by `discard`.
public actor CaptureQueue {
    /// How long an original stays on the device after the service confirmed it.
    public static let retention: TimeInterval = 30 * 24 * 3600
    /// Items handed to upload sessions at once. Each holds a copy of its
    /// payload as a body file until its task ends.
    public static let maximumUploads = 4
    /// A claim from a session this process does not hold (the share
    /// extension's, seen from the app) is released after this long: its
    /// process is gone and the system would have reported it by now. A
    /// release can at worst send the item again, which the service answers as
    /// a duplicate.
    public static let foreignClaimLimit: TimeInterval = 24 * 3600

    private let store: CaptureStore
    private let bodies: CaptureStore
    private let client: CaptureClient
    private let device: CaptureDevice
    private let clientLabel: String
    private let policy: RetryPolicy
    private let now: @Sendable () -> Date
    private let random: @Sendable () -> Double
    private let uninterrupted: Uninterrupted
    /// Sessions whose `reconcile` or `complete` pass was skipped (the system
    /// gave no time, or the directory could not be opened). Their claims may be
    /// stale, so the next `dispatch` reconciles them again before sending.
    private var reconcileOwed: Set<String> = []

    /// - Parameter uninterrupted: runs the lock's critical section so the
    ///   process is not suspended inside it; tests replace it.
    public init(directory: URL, client: CaptureClient, device: CaptureDevice, clientLabel: String,
                policy: RetryPolicy = .init(), now: @escaping @Sendable () -> Date = { Date() },
                random: @escaping @Sendable () -> Double = { Double.random(in: 0...1) },
                uninterrupted: @escaping Uninterrupted = CaptureQueue.holdingProcessAwake) {
        self.uninterrupted = uninterrupted
        self.store = CaptureStore(directory: directory)
        self.bodies = CaptureStore(directory: directory.appendingPathComponent("uploads", isDirectory: true))
        self.client = client
        self.device = device
        self.clientLabel = clientLabel
        self.policy = policy
        self.now = now
        self.random = random
    }

    /// Persists a capture and returns its record. When this returns, the
    /// capture survives a crash: the payload is written first, then the record,
    /// each atomically; the record's rename is the commit point.
    @discardableResult
    public func enqueue(_ draft: CaptureDraft, id: UUID = UUID()) throws -> QueuedCapture {
        let ms = CaptureTime.milliseconds(draft.capturedAt)
        let key = CaptureTime.sequencePrefix(milliseconds: ms) + "-" + id.uuidString.lowercased()
        // A keyboard note may be handed over again after interruption between enqueue and removal.
        if let existing = record(sequenceKey: key) { return existing }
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

    // MARK: - Delivery

    /// Reconciles this session's claims with the tasks the system still holds
    /// for it. Run once per process, before its first dispatch: a claim whose
    /// task is gone (the owner force-quit the app, the system dropped it) is
    /// released so the item is sent again; a task no claim knows (a crash
    /// between starting it and recording the claim) is cancelled.
    public func reconcile(_ session: any UploadSession) async {
        let tasks = await session.outstanding()
        let ran: Void? = locked {
            var claimed = Set<Int>()
            for record in (try? store.records()) ?? [] {
                guard let claim = record.upload, claim.session == session.identifier else { continue }
                if tasks[claim.task] == record.sequenceKey, record.state == .pending {
                    claimed.insert(claim.task)
                } else {
                    release(record)
                }
            }
            for task in tasks.keys where !claimed.contains(task) { session.cancel(task) }
            sweepBodies()
        }
        if ran != nil { reconcileOwed.remove(session.identifier) } else { reconcileOwed.insert(session.identifier) }
    }

    /// Hands waiting items to `session`, oldest first, up to `maximumUploads`
    /// in flight. `now` means the owner is here: a refused credential is
    /// tried again and a retry waiting out its backoff starts at once.
    @discardableResult
    public func dispatch(_ session: any UploadSession, now owner: Bool = false) async -> DispatchResult {
        let cannotOpen = DispatchResult(started: 0, uploading: 0, pending: 0, unauthorized: false,
                                        problem: "The capture queue cannot be opened yet.")
        if reconcileOwed.contains(session.identifier) {
            await reconcile(session)
            if reconcileOwed.contains(session.identifier) { return cannotOpen }
        }
        let headers = await client.headers()
        let result = locked { () -> DispatchResult in
            let at = now()
            store.sweepOrphans(olderThan: at.addingTimeInterval(-3600))
            store.removeDelivered(before: at.addingTimeInterval(-Self.retention))
            for record in (try? pending()) ?? [] {
                guard let claim = record.upload else { continue }
                if claim.session == session.identifier {
                    // The owner is here: a retry waiting out its backoff goes now.
                    if owner, let notBefore = claim.notBefore, notBefore > at {
                        session.cancel(claim.task)
                        release(record)
                    }
                } else if at.timeIntervalSince(claim.since) > Self.foreignClaimLimit {
                    release(record)
                }
            }
            sweepBodies()
            if owner { try? store.remove(Self.pauseMarker) }

            var started = 0
            var unauthorized = store.exists(Self.pauseMarker)
            var problem: String?
            switch headers {
            case .failure(let failure):
                if failure.outcome == .unauthorized { unauthorized = true }
                if case .retry(let message) = failure.outcome { problem = message }
            case .success(let headers) where !unauthorized:
                var inFlight = ((try? pending()) ?? []).filter { $0.upload != nil }.count
                for record in (try? pending()) ?? [] where record.upload == nil && inFlight < Self.maximumUploads {
                    if start(record, through: session, headers: headers, notBefore: nil) { started += 1; inFlight += 1 }
                }
            case .success:
                break
            }
            let waiting = (try? pending()) ?? []
            return DispatchResult(started: started, uploading: waiting.filter { $0.upload != nil }.count,
                                  pending: waiting.count, unauthorized: unauthorized, problem: problem)
        }
        return result ?? cannotOpen
    }

    /// Records the end of an upload task and returns how it ended, or nil when
    /// it was not this item's current upload and changed nothing. Accepted or
    /// duplicate: delivered. Refused: kept with the reason. Unauthorized: kept
    /// as it was, and the queue pauses. Anything else: retried on the same
    /// session after a backoff that the system observes while the app is
    /// suspended. A confirmation is honored even from a task the queue had
    /// already given up on.
    @discardableResult
    public func complete(_ completion: UploadCompletion, session: any UploadSession) async -> DeliveryOutcome? {
        let headers = await client.headers()
        let outcome: DeliveryOutcome?? = locked { () -> DeliveryOutcome? in
            guard let key = completion.label, var record = record(sequenceKey: key) else { return nil }
            let outcome = CaptureClient.classify(completion.result)
            let current = record.upload.map { $0.session == completion.session && $0.task == completion.task } ?? false
            guard current else {
                guard case .delivered(let captureId, _, _) = outcome, record.state == .pending else { return nil }
                if let claim = record.upload, claim.session == session.identifier { session.cancel(claim.task) }
                release(record)
                update(record) { $0.upload = nil; $0.state = .delivered(at: now(), captureId: captureId); $0.lastError = nil }
                return outcome
            }
            release(record)
            record.upload = nil
            switch outcome {
            case .delivered(let captureId, _, _):
                update(record) { $0.state = .delivered(at: now(), captureId: captureId); $0.lastError = nil }
            case .rejected(let reason, let message):
                update(record) { $0.state = .rejected(reason: reason, message: message) }
            case .unauthorized:
                try? store.write(Data(), to: Self.pauseMarker)
            case .retry(let message):
                record.attempts += 1
                record.lastError = message
                update(record) { $0.attempts = record.attempts; $0.lastError = message }
                if case .success(let headers) = headers, !store.exists(Self.pauseMarker) {
                    let delay = policy.delay(attempt: record.attempts, random: random())
                    start(record, through: session, headers: headers, notBefore: now().addingTimeInterval(delay))
                }
            }
            return outcome
        }
        guard let outcome else {
            // The task ended but its claim could not be cleared: the next dispatch reconciles.
            reconcileOwed.insert(session.identifier)
            return nil
        }
        return outcome
    }

    /// Writes the body, starts the task, then commits the claim. A failure at
    /// any step leaves the item unclaimed, its body removed.
    @discardableResult
    private func start(_ record: QueuedCapture, through session: any UploadSession, headers: [String: String],
                       notBefore: Date?) -> Bool {
        var payload: URL?
        if let file = record.payloadFile {
            guard store.exists(file) else {
                update(record) { $0.state = .rejected(reason: "payloadMissing", message: "The file for this capture is missing.") }
                return false
            }
            payload = store.url(file)
        }
        let body = record.sequenceKey + "-" + UUID().uuidString.lowercased().prefix(8) + ".body"
        var task: Int?
        do {
            try bodies.prepare()
            let request = try client.prepare(record, payloadFile: payload, headers: headers, body: bodies.url(body))
            task = try session.upload(request, body: bodies.url(body), label: record.sequenceKey, notBefore: notBefore)
            var claimed = record
            claimed.upload = UploadClaim(session: session.identifier, task: task!, body: body, since: now(), notBefore: notBefore)
            try store.save(claimed)
            return true
        } catch {
            if let task { session.cancel(task) }
            try? bodies.remove(body)
            update(record) { $0.lastError = "Could not prepare the upload: \(error.localizedDescription)" }
            return false
        }
    }

    /// Drops an item's claim and its body file. Its task, if any, is no longer listened to.
    private func release(_ record: QueuedCapture) {
        guard let claim = record.upload else { return }
        try? bodies.remove(claim.body)
        update(record) { $0.upload = nil }
    }

    /// Removes body files no claim refers to: the task they fed has ended,
    /// or a pass stopped between writing one and committing its claim.
    private func sweepBodies() {
        let referenced = Set(((try? store.records()) ?? []).compactMap { $0.upload?.body })
        let names = (try? FileManager.default.contentsOfDirectory(atPath: bodies.directory.path)) ?? []
        for name in names where !referenced.contains(name) { try? bodies.remove(name) }
    }

    /// Runs `body` holding the queue's lock, shared with every process using
    /// this directory, on the calling thread (the actor's), inside a process
    /// assertion that spans taking and releasing the lock, so iOS cannot
    /// suspend the process in between. Nil when the directory cannot be
    /// opened or the system gives no time (the caller treats both as "try
    /// again later").
    private func locked<T>(_ body: () -> T) -> T? {
        // `uninterrupted` runs the closure synchronously on this thread, so nothing else touches `result`.
        nonisolated(unsafe) var result: T?
        let ran = uninterrupted {
            guard (try? store.prepare()) != nil, let lock = try? QueueLock(store.url(".queue.lock")) else { return }
            defer { lock.release() }
            result = body()
        }
        return ran ? result : nil
    }

    /// The system's assertion that keeps the process running while `work`
    /// runs (`performExpiringActivity`, unavailable on macOS, where nothing
    /// suspends a process this way). `work` runs on the calling thread; the
    /// assertion is held from the system's block until `work` returns. False,
    /// with `work` not run, when the system says time is already up. `work`
    /// is short; it cannot be interrupted if the assertion later expires.
    public static func holdingProcessAwake(_ work: () -> Void) -> Bool {
        #if os(iOS) || os(watchOS)
        let assertion = ProcessAssertion()
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Humanware capture queue") { expired in
            assertion.hold(granted: !expired)
        }
        guard assertion.waitForAnswer() else { return false }
        work()
        assertion.release()
        return true
        #else
        work()
        return true
        #endif
    }

    /// Present after the service refused the credential; removed when the owner is back.
    static let pauseMarker = ".unauthorized"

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
                  recording: RecordingSummary(duration: recording.duration, interruption: recording.interruption,
                                             microphone: recording.input?.label),
                  location: recording.location)
    }
}

/// Runs a short piece of work so the process cannot be suspended while it
/// runs; returns whether it ran.
public typealias Uninterrupted = @Sendable (_ work: () -> Void) -> Bool

#if os(iOS) || os(watchOS)
/// The system's block, seen from the thread that wants to work: the block says
/// once whether time was granted and, if so, stays blocked (holding the
/// assertion) until `release`. The system calls the block a second time, with
/// `expired`, if time runs out meanwhile; that call changes nothing.
private final class ProcessAssertion: @unchecked Sendable {
    private let lock = NSLock()
    private let answered = DispatchSemaphore(value: 0)
    private let finished = DispatchSemaphore(value: 0)
    private var seen = false
    private var granted = false

    /// Called on the system's thread.
    func hold(granted time: Bool) {
        let first = lock.withLock { () -> Bool in defer { seen = true }; if !seen { granted = time }; return !seen }
        guard first else { return }
        answered.signal()
        if time { finished.wait() }
    }

    /// Whether the system granted time; waits for its answer.
    func waitForAnswer() -> Bool {
        answered.wait()
        return lock.withLock { granted }
    }

    func release() { finished.signal() }
}
#endif

/// An exclusive `flock` on a lock file, waiting for any other holder, which
/// holds it only for file operations. Closing the descriptor releases it,
/// including when the process dies.
private final class QueueLock: Sendable {
    private let fd: Int32

    init(_ url: URL) throws {
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else {
                close(fd)
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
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
