import Foundation

/// Everything that identifies a capture to the service, fixed when recording
/// starts and never regenerated: retries and relays send the same values, so
/// the service recognizes one recording as one capture.
public struct CaptureIdentity: Codable, Sendable, Equatable {
    public let id: UUID
    /// `<capturedAt ms, 15 digits>-<uuid>`: the file stem here and in the queue.
    public let sequenceKey: String
    /// The exact ISO 8601 string sent on every attempt (UTC, milliseconds).
    public let capturedAt: String
    public let device: CaptureDevice
    public let client: String
    public let context: String?

    public init(capturedAt: Date, device: CaptureDevice, client: String, context: String?, id: UUID = UUID()) {
        let ms = CaptureTime.milliseconds(capturedAt)
        self.id = id
        sequenceKey = CaptureTime.sequencePrefix(milliseconds: ms) + "-" + id.uuidString.lowercased()
        self.capturedAt = CaptureTime.iso(milliseconds: ms)
        self.device = device
        self.client = client
        self.context = context
    }

    /// Rebuilds the identity of audio whose manifest is gone, from its file name.
    init?(sequenceKey key: String, device: CaptureDevice, client: String) {
        let parts = key.split(separator: "-", maxSplits: 1).map(String.init)
        guard parts.count == 2, parts[0].count == 15, let ms = Int64(parts[0]), let id = UUID(uuidString: parts[1]),
              parts[1] == id.uuidString.lowercased() else { return nil }
        self.init(capturedAt: Date(timeIntervalSince1970: Double(ms) / 1000), device: device, client: client,
                  context: nil, id: id)
    }
}

/// A recording's durable record, committed before the UI shows "recording"
/// and rewritten atomically at every transition.
public struct RecordingManifest: Codable, Sendable, Equatable, Identifiable {
    public enum State: String, Codable, Sendable {
        /// The manifest exists; the microphone is not running yet.
        case preparing
        case recording
        /// Stopped by the owner and flushed: everything recorded is kept.
        case saved
        /// Ended by something else (a call, a route change, low storage, the
        /// app being killed). Everything up to `duration` is kept.
        case interrupted
    }

    public let identity: CaptureIdentity
    public var state: State
    /// Why the recording was interrupted, in words for the owner.
    public var interruption: String?
    /// The saved, playable duration in seconds, once it is known.
    public var duration: TimeInterval?
    public var location: CaptureLocation?
    /// The last reason it could not be handed to the queue; it is retried.
    public var problem: String?
    /// The microphone it was recorded from, when known.
    public var input: AudioInput?

    public var id: UUID { identity.id }
}

/// The microphone a recording came from, as the audio system named it, and
/// the format it delivered. Kept on this device; never sent.
public struct AudioInput: Codable, Sendable, Equatable {
    /// The port type, such as `BluetoothHFP`, `HeadsetMic` or `MicrophoneBuiltIn`.
    public var portType: String?
    /// The port's name, such as "AirPods Pro" or "iPhone Microphone".
    public var name: String?
    public var sampleRate: Double
    public var channels: Int

    public init(portType: String?, name: String?, sampleRate: Double, channels: Int) {
        self.portType = portType
        self.name = name
        self.sampleRate = sampleRate
        self.channels = channels
    }

    /// What the Capture screen shows: the port's name, else its type.
    public var label: String? { name ?? portType }
}

/// The persistent recordings directory: one manifest (`<key>.json`), the audio
/// as it was captured (`<key>.caf`, see `RecordingFile`), and, once stopped,
/// the media that is sent (`<key>.m4a`). A recording leaves this directory
/// only by being handed to its custodian (the device's capture queue), which
/// then owns the same file, or by the owner deleting it.
public actor RecordingStore {
    public typealias FreeSpace = @Sendable () -> Int64?

    #if os(watchOS)
    // The Watch records one microphone as mono PCM, about 5.8 MB a minute at
    // 48 kHz (half of stereo), and has little storage. The floor keeps room to
    // encode a full hour to the sent M4A (about 52 MB) beside its PCM; starting
    // needs about 13 more minutes of mono PCM above it, so a refused start
    // means the Watch really is nearly full.
    /// Refuse to start below this much free storage.
    public static let minimumFreeToStart: Int64 = 150_000_000
    /// Stop a recording cleanly below this much free storage.
    public static let minimumFreeWhileRecording: Int64 = 75_000_000
    #else
    /// Refuse to start below this much free storage.
    public static let minimumFreeToStart: Int64 = 200_000_000
    /// Stop a recording cleanly below this much free storage.
    public static let minimumFreeWhileRecording: Int64 = 100_000_000
    #endif

    public nonisolated let directory: URL
    private nonisolated let freeSpace: FreeSpace
    /// Recordings this process is writing; recovery leaves them alone.
    private var active: Set<UUID> = []
    private var reconciling = false

    public init(directory: URL, freeSpace: FreeSpace? = nil) {
        self.directory = directory
        let path = directory.deletingLastPathComponent().path
        self.freeSpace = freeSpace ?? {
            (try? FileManager.default.attributesOfFileSystem(forPath: path)[.systemFreeSize] as? NSNumber)?.int64Value
        }
    }

    /// Writable while locked after the first unlock, so recording continues
    /// with the screen off.
    static var fileAttributes: [FileAttributeKey: Any] {
        var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
        #if os(iOS) || os(watchOS)
        attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
        #endif
        return attributes
    }

    public nonisolated func freeBytes() -> Int64? { freeSpace() }

    public nonisolated func audioURL(_ key: String) -> URL { url(key + ".caf") }
    public nonisolated func mediaURL(_ key: String) -> URL { url(key + ".m4a") }
    /// What to play: the media that is sent if it exists, else the captured audio.
    public nonisolated func playableURL(_ manifest: RecordingManifest) -> URL? {
        let key = manifest.identity.sequenceKey
        return [mediaURL(key), audioURL(key)].first { FileManager.default.fileExists(atPath: $0.path) }
    }

    // MARK: - Recording lifecycle

    /// Proves a recording could be saved here now, by writing and removing a
    /// small file, before anything touches the microphone. Before the first
    /// unlock after a restart the files are still encrypted and this fails, so
    /// a Lock Screen start says why instead of showing a recording indicator.
    public func checkWritable() throws {
        do {
            try prepare()
            let probe = ".tmp-probe-" + UUID().uuidString
            try CaptureStore(directory: directory).write(Data(), to: probe)
            try CaptureStore(directory: directory).remove(probe)
        } catch {
            throw RecordingStoreError.storageLocked
        }
    }

    /// Commits the manifest, then creates the audio file. When this returns
    /// the recording survives a kill; only then may the UI show "recording".
    public func begin(_ identity: CaptureIdentity, sampleRate: Double, channels: Int,
                      input: AudioInput? = nil) throws -> RecordingFile {
        if let free = freeSpace(), free < Self.minimumFreeToStart { throw RecordingStoreError.lowStorage }
        try prepare()
        active.insert(identity.id)
        do {
            try save(RecordingManifest(identity: identity, state: .preparing, input: input))
            return try RecordingFile.create(at: audioURL(identity.sequenceKey), sampleRate: sampleRate, channels: channels)
        } catch {
            active.remove(identity.id)
            try? remove(identity.sequenceKey)
            throw error
        }
    }

    public func markRecording(_ id: UUID) throws {
        try change(id) { $0.state = .recording }
    }

    /// Closes the audio and commits the final state with the duration on
    /// disk. A recording with no audio at all is removed: there is nothing to keep.
    @discardableResult
    public func finish(_ id: UUID, file: RecordingFile, interruption: String? = nil) throws -> RecordingManifest? {
        defer { active.remove(id) }
        try? file.close()
        guard let manifest = try manifest(id) else { return nil }
        let recovered = try RecordingFile.recover(file.url)
        if recovered.frames == 0 {
            try remove(manifest.identity.sequenceKey)
            return nil
        }
        var updated = manifest
        updated.state = interruption == nil ? .saved : .interrupted
        updated.interruption = interruption
        updated.duration = Double(recovered.frames) / recovered.sampleRate
        try save(updated)
        return updated
    }

    /// Removes a recording that began but never ran, whatever is in its file:
    /// the manifest and audio go, and nothing reaches the queue. For a start
    /// that is tried again; `finish` is for a recording that ran.
    public func abandon(_ id: UUID, file: RecordingFile) throws {
        defer { active.remove(id) }
        try? file.close()
        if let manifest = try manifest(id) { try remove(manifest.identity.sequenceKey) }
    }

    /// Adds the place, if the recording has not been handed to the queue yet.
    public func setLocation(_ location: CaptureLocation, for id: UUID) {
        try? change(id) { $0.location = location }
    }

    /// Recordings still on this side of the queue, oldest first.
    public func list() -> [RecordingManifest] {
        keys().compactMap { try? read($0) }
    }

    /// Removes a recording that was not delivered. Only an explicit, confirmed
    /// owner action calls this.
    public func discard(_ id: UUID) throws {
        guard !active.contains(id), let manifest = try manifest(id) else { throw CaptureError.notFound(id) }
        try remove(manifest.identity.sequenceKey)
    }

    // MARK: - Recovery and hand-over

    /// Reconciles the directory with the custodian and hands every finished
    /// recording to it. Run at launch, after a recording ends, and whenever
    /// the app comes forward. Nothing with audio is deleted unless the
    /// custodian already holds it.
    ///
    /// - A key the custodian already holds: leftovers here are removed.
    /// - Audio with no manifest (or an unreadable one): a manifest is rebuilt
    ///   from the file name, marked interrupted.
    /// - A manifest still preparing or recording that this process is not
    ///   writing: the app stopped mid-recording; it becomes interrupted at the
    ///   duration on disk.
    /// - A manifest with no audio: removed if it never started, otherwise kept
    ///   with a problem so the owner sees it.
    /// - Saved and interrupted recordings are encoded once and handed over.
    ///
    /// Returns what is left here afterwards.
    @discardableResult
    public func reconcile(into custodian: any RecordingCustodian, device: CaptureDevice, client: String) async -> [RecordingManifest] {
        guard !reconciling else { return list() }
        reconciling = true
        defer { reconciling = false }
        sweepTemporaryFiles()
        for key in keys() {
            guard let manifest = await recover(key, custodian: custodian, device: device, client: client),
                  manifest.state == .saved || manifest.state == .interrupted, !active.contains(manifest.id),
                  FileManager.default.fileExists(atPath: mediaURL(key).path)
                    || FileManager.default.fileExists(atPath: audioURL(key).path)
            else { continue }
            await handOver(manifest, to: custodian)
        }
        return list()
    }

    private func recover(_ key: String, custodian: any RecordingCustodian, device: CaptureDevice, client: String) async -> RecordingManifest? {
        let fm = FileManager.default
        if await custodian.holds(sequenceKey: key) {
            try? remove(key)
            return nil
        }
        let hasAudio = fm.fileExists(atPath: audioURL(key).path), hasMedia = fm.fileExists(atPath: mediaURL(key).path)
        var manifest: RecordingManifest
        if let stored = try? read(key) {
            manifest = stored
        } else {
            guard hasAudio || hasMedia, let identity = CaptureIdentity(sequenceKey: key, device: device, client: client)
            else { return nil } // A manifest we cannot read and no audio: left as it is.
            manifest = RecordingManifest(identity: identity, state: .interrupted,
                                         interruption: "Recovered without its record.")
        }
        if active.contains(manifest.id) { return manifest }
        let original = manifest
        if hasAudio, let recovered = try? RecordingFile.recover(audioURL(key)) {
            if recovered.frames == 0, !hasMedia, manifest.state == .preparing || manifest.state == .recording {
                try? remove(key) // The microphone never delivered a sample.
                return nil
            }
            manifest.duration = Double(recovered.frames) / recovered.sampleRate
        } else if !hasAudio, !hasMedia {
            if manifest.state == .preparing {
                try? remove(key)
                return nil
            }
            manifest.problem = "The audio for this recording is missing."
        }
        if manifest.state == .preparing || manifest.state == .recording {
            manifest.state = .interrupted
            manifest.interruption = "The app stopped while recording."
        }
        if manifest != original || (try? read(key)) == nil { try? save(manifest) }
        return manifest
    }

    /// Encodes once (the M4A is kept, so a retry never re-encodes), hands it
    /// to the custodian, then removes the copies here, manifest last.
    private func handOver(_ manifest: RecordingManifest, to custodian: any RecordingCustodian) async {
        let key = manifest.identity.sequenceKey
        let source = audioURL(key), media = mediaURL(key)
        do {
            if !FileManager.default.fileExists(atPath: media.path) {
                // Off this actor, so a long encode never delays starting the next recording.
                _ = try await Task.detached(priority: .utility) { try UploadEncoder.encode(source, to: media) }.value
            }
            try await custodian.takeCustody(of: manifest, media: media)
            try? remove(key)
        } catch {
            try? change(manifest.id) { $0.problem = error.localizedDescription }
        }
    }

    // MARK: - Files

    private nonisolated func url(_ name: String) -> URL { directory.appendingPathComponent(name, isDirectory: false) }

    private func prepare() throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
            #if os(iOS) || os(watchOS)
            attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
            #endif
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: attributes)
        }
        try CaptureStore.excludeFromBackup(directory)
    }

    /// Every recording key present as a manifest or audio, oldest first.
    private func keys() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var keys = Set<String>()
        for name in names where !name.hasPrefix(".") {
            for suffix in [".json", ".caf", ".m4a"] where name.hasSuffix(suffix) {
                keys.insert(String(name.dropLast(suffix.count)))
            }
        }
        return keys.sorted()
    }

    private func manifest(_ id: UUID) throws -> RecordingManifest? {
        keys().lazy.compactMap { try? self.read($0) }.first { $0.id == id }
    }

    private func read(_ key: String) throws -> RecordingManifest {
        let manifest = try JSONDecoder().decode(RecordingManifest.self, from: Data(contentsOf: url(key + ".json")))
        guard manifest.identity.sequenceKey == key else { throw CocoaError(.fileReadCorruptFile) }
        return manifest
    }

    private func save(_ manifest: RecordingManifest) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try CaptureStore(directory: directory).write(encoder.encode(manifest), to: manifest.identity.sequenceKey + ".json")
    }

    private func change(_ id: UUID, _ body: (inout RecordingManifest) -> Void) throws {
        guard var manifest = try manifest(id) else { throw CaptureError.notFound(id) }
        body(&manifest)
        try save(manifest)
    }

    /// Audio first, manifest last: a crash part-way leaves a manifest, which
    /// the next reconcile finishes removing.
    private func remove(_ key: String) throws {
        let store = CaptureStore(directory: directory)
        for name in [key + ".caf", key + ".m4a", key + ".json"] { try store.remove(name) }
    }

    /// Temporary files from an encode or a manifest write that never finished.
    /// They are never the only copy of anything.
    private func sweepTemporaryFiles() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(".tmp-") { try? FileManager.default.removeItem(at: url(name)) }
    }
}

public enum RecordingStoreError: Error, Sendable, Equatable, LocalizedError {
    case lowStorage
    /// The store cannot be written, as before the first unlock after a restart.
    case storageLocked

    public var errorDescription: String? {
        switch self {
        case .lowStorage: "This device is almost out of storage, so recording did not start."
        case .storageLocked: "Recording did not start because this device's storage is locked. After a restart, unlock it once, then try again."
        }
    }
}

/// Takes finished recordings from a `RecordingStore`: the capture queue, on
/// the iPhone, the Watch and the Mac.
public protocol RecordingCustodian: Sendable {
    /// Whether this recording was already taken; the store then removes its leftovers.
    func holds(sequenceKey: String) async -> Bool
    /// Takes the finished media durably, by hard link, never through memory.
    /// When this returns the store removes its copies; if it throws, the store
    /// keeps them and tries again later. Taking the same recording twice is a no-op.
    func takeCustody(of recording: RecordingManifest, media: URL) async throws
}

/// What the queue keeps about a recording, for display only; never sent.
public struct RecordingSummary: Codable, Sendable, Equatable {
    public var duration: TimeInterval?
    public var interruption: String?
    /// The microphone's name (`AudioInput.label`), when known.
    public var microphone: String?

    public init(duration: TimeInterval?, interruption: String?, microphone: String? = nil) {
        self.duration = duration
        self.interruption = interruption
        self.microphone = microphone
    }
}
