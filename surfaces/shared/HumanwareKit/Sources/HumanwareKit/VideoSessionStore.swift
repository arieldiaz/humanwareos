import Foundation
#if canImport(AVFoundation) && !os(watchOS)
import AVFoundation
#endif

public enum VideoSessionError: Error, Sendable, Equatable, LocalizedError {
    case lowStorage
    /// The folder cannot be written, as before the first unlock after a restart.
    case storageLocked
    case invalidLabel
    case tooManyTakes
    case notFound
    /// The session is no longer the owner's to edit, or is still recording.
    case closed

    public var errorDescription: String? {
        switch self {
        case .lowStorage: "This iPhone is almost out of storage, so recording did not start."
        case .storageLocked: "Recording did not start because this iPhone's storage is locked. After a restart, unlock it once, then try again."
        case .invalidLabel: "That label cannot be used."
        case .tooManyTakes: "This session already has the most takes it can hold."
        case .notFound: "That session is no longer on this iPhone."
        case .closed: "This session can no longer be changed here."
        }
    }
}

/// The video sessions on this device, one folder each: `session.json` (the
/// record, committed before recording starts and rewritten at every change)
/// and `take-<n>.mov`, the movie files, which are never copied. A session
/// leaves only by the owner deleting it, or thirty days after the service
/// confirmed it. Nothing unsent is ever removed by the store itself.
///
/// Used by one process. Every method is synchronous under one lock, so no
/// caller can see a half-made change; the two that read whole files
/// (`closeTake`, `recoverInterrupted`) do that outside the lock and then
/// commit in one step.
public final class VideoSessionStore: @unchecked Sendable {
    /// How long a confirmed session stays on the device, as recordings do.
    public static let retention = CaptureQueue.retention
    /// A take stops, and is saved, with this much room left.
    public static let stopBelowFreeBytes: Int64 = 1_000_000_000
    /// A session starts only with this much room: the gigabyte to keep and one more to record into.
    public static let startNeedsFreeBytes: Int64 = 2_000_000_000
    public static let maximumTakes = 99

    public typealias FreeSpace = @Sendable () -> Int64?
    /// The playable length of a movie file, when the platform can read it.
    public typealias MovieDuration = @Sendable (URL) async -> TimeInterval?

    public let directory: URL
    private let now: @Sendable () -> Date
    private let freeSpace: FreeSpace
    private let movieDuration: MovieDuration
    private let lock = NSLock()
    /// Sessions this process is recording; recovery leaves them alone.
    private var live: Set<String> = []

    public init(directory: URL, now: @escaping @Sendable () -> Date = { Date() }, freeSpace: FreeSpace? = nil,
                movieDuration: @escaping MovieDuration = VideoSessionStore.readMovieDuration) {
        self.directory = directory
        self.now = now
        self.movieDuration = movieDuration
        let path = directory.deletingLastPathComponent().path
        self.freeSpace = freeSpace ?? {
            (try? FileManager.default.attributesOfFileSystem(forPath: path)[.systemFreeSize] as? NSNumber)?.int64Value
        }
    }

    public func freeBytes() -> Int64? { freeSpace() }

    // MARK: - Recording

    /// Commits a new session's record, then returns it. When this returns the
    /// session survives a kill; only then may the screen say "recording".
    /// Makes the sessions folder and marks it out of device backups, every time:
    /// `CaptureStore.prepare` does both only when it creates the folder, and the
    /// mark can be lost if the folder is ever recreated, so it is set again at
    /// each start and each launch. The mark on a folder covers everything in it.
    ///
    /// File protection: the folder and each session's folder are created with
    /// `completeUntilFirstUserAuthentication` (`CaptureStore.prepare`), and
    /// `session.json` and the manifest's body files are written with the same
    /// class (`CaptureStore.write`). A take's movie is created by the camera
    /// inside its session folder; the recorder sets the same class on it when it starts.
    func prepareRoot() throws {
        let root = CaptureStore(directory: directory)
        try root.prepare()
        try CaptureStore.excludeFromBackup(directory)
    }

    public func begin(settings: VideoSettings, client: String, location: CaptureLocation?) throws -> VideoSessionRecord {
        if let free = freeSpace(), free < Self.startNeedsFreeBytes { throw VideoSessionError.lowStorage }
        let record = VideoSessionRecord(sessionId: VideoRules.newSessionId(), startedAt: VideoRules.iso(now()), client: client,
                                        location: location, settings: settings)
        try lock.withLock {
            do {
                try prepareRoot()
                try folder(record.id).prepare()
                try save(record)
            } catch {
                try? FileManager.default.removeItem(at: sessionDirectory(record.id))
                throw VideoSessionError.storageLocked
            }
            live.insert(record.id)
        }
        return record
    }

    /// The next take's file: `take-<n>.mov`, numbered after every take and
    /// every file already in the session, and not yet created.
    public func openTake(_ id: String) throws -> (index: Int, url: URL) {
        try lock.withLock {
            guard let record = read(id) else { throw VideoSessionError.notFound }
            guard record.phase == .recording else { throw VideoSessionError.closed }
            let onDisk = takeFiles(id).map(\.index)
            let next = (record.takes.map(\.index) + onDisk).max().map { $0 + 1 } ?? 1
            guard next <= Self.maximumTakes else { throw VideoSessionError.tooManyTakes }
            return (next, takeURL(id, next))
        }
    }

    /// Closes the take whose file the camera has finished (or was cut off in):
    /// size and digest come from the file, the length from the movie where it
    /// can be read and otherwise from the clock. A take with no bytes is
    /// removed and returns nil.
    @discardableResult
    public func closeTake(_ id: String, index: Int, startedAt: Date, endedBy: VideoEndedBy) async throws -> VideoTake? {
        let file = takeURL(id, index)
        guard let take = try await measure(file, index: index, startedAt: startedAt, endedBy: endedBy) else {
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        try lock.withLock {
            guard var record = read(id) else { throw VideoSessionError.notFound }
            record.takes.removeAll { $0.index == index }
            record.takes.append(take)
            record.takes.sort { $0.index < $1.index }
            try save(record)
        }
        return take
    }

    public func addEvent(_ id: String, kind: String, detail: String) {
        _ = change(id) { $0.events.append(VideoEvent(at: VideoRules.iso(now()), kind: kind, detail: detail)) }
    }

    /// What the camera was actually set to, once it is known.
    public func setSettings(_ id: String, _ settings: VideoSettings) {
        _ = change(id) { $0.settings = settings }
    }

    public func setLocation(_ id: String, _ location: CaptureLocation) {
        _ = change(id) { if $0.location == nil { $0.location = location } }
    }

    /// Ends the session at Stop. A session with no take at all is removed and nil returned.
    @discardableResult
    public func finish(_ id: String) throws -> VideoSessionRecord? {
        try lock.withLock {
            live.remove(id)
            guard var record = read(id) else { throw VideoSessionError.notFound }
            guard !record.takes.isEmpty else {
                try? remove(id)
                return nil
            }
            record.endedAt = VideoRules.iso(now())
            record.phase = .saved
            try save(record)
            return record
        }
    }

    /// Finishes every session a dead process left recording: files the
    /// manifest does not list are added as `recovered` takes, and the session
    /// ends at the last moment its files show. A session with no bytes is removed.
    @discardableResult
    public func recoverInterrupted() async -> [VideoSessionRecord] {
        try? prepareRoot()
        let open = lock.withLock { readAll().filter { $0.phase == .recording && !live.contains($0.id) } }
        var recovered: [VideoSessionRecord] = []
        for record in open {
            let listed = Set(record.takes.map(\.index))
            var found: [VideoTake] = []
            var lastSeen = record.takes.compactMap { take in
                VideoRules.date(take.startedAt).map { $0.addingTimeInterval(take.durationSeconds) }
            }.max() ?? record.startedDate ?? now()
            for (index, file) in takeFiles(record.id) where !listed.contains(index) {
                let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
                let modified = attributes?[.modificationDate] as? Date
                let created = (attributes?[.creationDate] as? Date) ?? modified ?? now()
                if let take = try? await measure(file, index: index, startedAt: created, endedBy: .recovered, endedAt: modified) {
                    found.append(take)
                    lastSeen = max(lastSeen, modified ?? lastSeen)
                } else {
                    try? FileManager.default.removeItem(at: file)
                }
            }
            let end = lastSeen
            let saved: VideoSessionRecord?? = lock.withLock {
                guard var current = read(record.id), current.phase == .recording, !live.contains(record.id) else { return nil }
                current.takes = (current.takes + found).sorted { $0.index < $1.index }
                guard !current.takes.isEmpty else {
                    try? remove(record.id)
                    return .some(nil)
                }
                current.endedAt = VideoRules.iso(end)
                current.phase = .saved
                if !found.isEmpty {
                    current.events.append(VideoEvent(at: VideoRules.iso(now()), kind: "recovered",
                                                     detail: "The app stopped while recording; \(found.count) take(s) were recovered."))
                }
                guard (try? save(current)) != nil else { return nil }
                return .some(current)
            }
            if let saved, let saved { recovered.append(saved) }
        }
        return recovered
    }

    // MARK: - The owner's changes

    /// `nil` clears the label. Allowed until the service confirms the session.
    public func setLabel(_ id: String, _ label: String?) throws {
        if let label, !VideoRules.isValidLabel(label) { throw VideoSessionError.invalidLabel }
        try edit(id) { $0.label = label }
    }

    public func setNote(_ id: String, _ note: String?) throws {
        let trimmed = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        try edit(id) { $0.note = trimmed?.isEmpty == false ? note : nil }
    }

    private func edit(_ id: String, _ body: (inout VideoSessionRecord) -> Void) throws {
        try lock.withLock {
            guard var record = read(id) else { throw VideoSessionError.notFound }
            guard record.canEdit else { throw VideoSessionError.closed }
            body(&record)
            try save(record)
        }
    }

    /// Puts a refused session back in line, for the owner's Retry.
    public func retry(_ id: String) {
        _ = change(id) {
            $0.delivery.refusal = nil
            $0.delivery.attempts = 0
            $0.delivery.damaged = 0
            $0.delivery.lastError = nil
        }
    }

    /// Removes a session and its files. Only an explicit owner action calls this
    /// for an unsent one; the app asks first.
    public func discard(_ id: String) throws {
        try lock.withLock {
            guard !live.contains(id) else { throw VideoSessionError.closed }
            guard read(id) != nil else { throw VideoSessionError.notFound }
            try remove(id)
        }
    }

    /// Removes sessions the service confirmed more than `retention` ago. Never an unsent one.
    public func removeExpired() {
        let cutoff = now().addingTimeInterval(-Self.retention)
        lock.withLock {
            for record in readAll() {
                if let at = record.delivery.deliveredAt, at < cutoff { try? remove(record.id) }
            }
        }
    }

    // MARK: - Reading

    /// Every readable session, oldest first. Unreadable records are skipped and left in place.
    private func readAll() -> [VideoSessionRecord] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter(VideoRules.isValidSessionId).compactMap { read($0) }.sorted { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }
    }

    public func record(_ id: String) -> VideoSessionRecord? { lock.withLock { read(id) } }

    /// Every readable session, oldest first.
    public func sessions() -> [VideoSessionRecord] { lock.withLock { readAll() } }

    public func sessionDirectory(_ id: String) -> URL { directory.appendingPathComponent(id, isDirectory: true) }

    public func takeURL(_ id: String, _ index: Int) -> URL {
        sessionDirectory(id).appendingPathComponent("take-\(index).mov", isDirectory: false)
    }

    // MARK: - Delivery's hooks

    /// Rewrites a record, unless it was removed meanwhile. Returns the new record.
    @discardableResult
    func change(_ id: String, _ body: (inout VideoSessionRecord) -> Void) -> VideoSessionRecord? {
        lock.withLock {
            guard var record = read(id) else { return nil }
            let before = record
            body(&record)
            guard record != before else { return record }
            return (try? save(record)) == nil ? nil : record
        }
    }

    /// Present after the service refused this device's pairing; removed when the owner is back.
    public var isPaused: Bool { lock.withLock { FileManager.default.fileExists(atPath: directory.appendingPathComponent(".unauthorized").path) } }

    func setPaused(_ paused: Bool) {
        lock.withLock {
            let marker = directory.appendingPathComponent(".unauthorized")
            if paused {
                try? CaptureStore(directory: directory).prepare()
                try? CaptureStore(directory: directory).write(Data(), to: ".unauthorized")
            } else {
                try? FileManager.default.removeItem(at: marker)
            }
        }
    }

    /// Writes a body file for the manifest in the session's folder and returns its name.
    func writeBody(_ data: Data, for id: String) throws -> String {
        let name = "manifest-" + UUID().uuidString.lowercased().prefix(8) + ".body"
        try lock.withLock { try folder(id).write(data, to: name) }
        return name
    }

    func bodyURL(_ id: String, _ name: String) -> URL { sessionDirectory(id).appendingPathComponent(name, isDirectory: false) }

    func removeBody(_ id: String, _ name: String) {
        lock.withLock { try? folder(id).remove(name) }
    }

    /// Removes body files no claim refers to: the task they fed has ended.
    func sweepBodies() {
        lock.withLock {
            for record in readAll() {
                let names = (try? FileManager.default.contentsOfDirectory(atPath: sessionDirectory(record.id).path)) ?? []
                for name in names where name.hasSuffix(".body") && name != record.delivery.claim?.body {
                    try? folder(record.id).remove(name)
                }
            }
        }
    }

    // MARK: - Files

    private func folder(_ id: String) -> CaptureStore { CaptureStore(directory: sessionDirectory(id)) }

    private func read(_ id: String) -> VideoSessionRecord? {
        guard let data = try? Data(contentsOf: sessionDirectory(id).appendingPathComponent("session.json")),
              let record = try? Self.decoder.decode(VideoSessionRecord.self, from: data), record.sessionId == id else { return nil }
        return record
    }

    private func save(_ record: VideoSessionRecord) throws {
        try folder(record.id).write(try Self.encoder.encode(record), to: "session.json")
    }

    /// Take files by number, in order.
    private func takeFiles(_ id: String) -> [(index: Int, url: URL)] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: sessionDirectory(id).path)) ?? []
        return names.compactMap { name -> (Int, URL)? in
            guard name.hasPrefix("take-"), name.hasSuffix(".mov"), let index = Int(name.dropFirst(5).dropLast(4)), index >= 1 else { return nil }
            return (index, sessionDirectory(id).appendingPathComponent(name))
        }.sorted { $0.0 < $1.0 }.map { (index: $0.0, url: $0.1) }
    }

    /// Movie files first, record last: a crash part-way leaves a record whose
    /// files are gone, never footage with no record.
    private func remove(_ id: String) throws {
        for file in takeFiles(id) { try FileManager.default.removeItem(at: file.url) }
        let folder = sessionDirectory(id)
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("session.json"))
        try FileManager.default.removeItem(at: folder)
    }

    /// Size, digest and length of a finished file, or nil when it holds no bytes.
    private func measure(_ file: URL, index: Int, startedAt: Date, endedBy: VideoEndedBy, endedAt: Date? = nil) async throws -> VideoTake? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value, size > 0 else {
            return nil
        }
        let digest = try await Task.detached(priority: .utility) { try DeviceSignature.digest(of: file) }.value
        let clock = (endedAt ?? now()).timeIntervalSince(startedAt)
        let length = await movieDuration(file) ?? max(0, clock)
        return VideoTake(index: index, bytes: size, sha256: digest, startedAt: VideoRules.iso(startedAt),
                         durationSeconds: (length * 10).rounded() / 10, endedBy: endedBy)
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// The length AVFoundation reads from the movie; nil where it cannot
    /// (a file cut off before its first fragment ended, or watchOS).
    public static func readMovieDuration(_ file: URL) async -> TimeInterval? {
        #if canImport(AVFoundation) && !os(watchOS)
        guard let duration = try? await AVURLAsset(url: file).load(.duration) else { return nil }
        let seconds = CMTimeGetSeconds(duration)
        return seconds.isFinite && seconds > 0 ? seconds : nil
        #else
        return nil
        #endif
    }
}
