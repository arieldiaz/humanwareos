import AVFAudio
import Foundation
import Observation

/// Records the microphone into the `RecordingStore`. The manifest is committed
/// before `current` is set, so nothing shows "recording" that a kill could
/// lose. Stop saves; delivery is the caller's next step (`onEnd`).
///
/// Anything that stops the microphone other than Stop (a call, another app, a
/// route change, the audio system restarting, a failed write, low storage)
/// ends the recording as interrupted at the duration actually saved. It is
/// never resumed silently, so a gap can never be hidden.
///
/// Uses only AVFAudio API available on iOS, watchOS and macOS. On iOS the app
/// declares the `audio` background mode, so locking or leaving the app does
/// not stop the session; that is compiled here, and proven only on a device.
/// On the Watch, which has one microphone, the recording is mono PCM: half the
/// storage of stereo and nothing lost, since the sent file is upmixed to stereo.
@MainActor @Observable
public final class VoiceRecorder {
    public enum Failure: Error, Equatable, LocalizedError {
        case microphoneDenied
        case lowStorage
        /// Nothing can be saved yet, as before the first unlock after a restart.
        case storageLocked
        case couldNotStart(String)

        public var errorDescription: String? {
            switch self {
            case .microphoneDenied: "Allow the microphone in Settings to record."
            case .lowStorage: RecordingStoreError.lowStorage.errorDescription
            case .storageLocked: RecordingStoreError.storageLocked.errorDescription
            case .couldNotStart(let detail): "Recording could not start: \(detail)"
            }
        }
    }

    /// The recording in progress; nil when idle.
    public private(set) var current: RecordingManifest?
    /// When the microphone started, for the elapsed-time display.
    public private(set) var startedAt: Date?
    /// Called when a recording ends, by Stop or by interruption, after it is saved.
    @ObservationIgnored public var onEnd: ((RecordingManifest) -> Void)?

    public let store: RecordingStore
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var file: RecordingFile?
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    #if os(watchOS)
    static let maximumChannels = 1
    #else
    static let maximumChannels = 2
    #endif

    public init(store: RecordingStore) { self.store = store }

    public var isRecording: Bool { current != nil }

    /// Saved seconds so far, read from the file.
    public var savedDuration: TimeInterval { file?.duration ?? 0 }

    public func start(_ identity: CaptureIdentity) async throws {
        guard current == nil, engine == nil else { return }
        // Storage first: before the first unlock nothing can be saved, and the
        // microphone (and its indicator) must not start for a recording that cannot be kept.
        do { try await store.checkWritable() } catch { throw Failure.storageLocked }
        guard await AVAudioApplication.requestRecordPermission() else { throw Failure.microphoneDenied }
        if let free = store.freeBytes(), free < RecordingStore.minimumFreeToStart { throw Failure.lowStorage }
        do {
            try Self.activateSession()
        } catch {
            throw Failure.couldNotStart(error.localizedDescription)
        }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            Self.deactivateSession()
            throw Failure.couldNotStart("No microphone is available.")
        }
        let file: RecordingFile
        do {
            file = try await store.begin(identity, sampleRate: format.sampleRate,
                                         channels: min(Int(format.channelCount), Self.maximumChannels))
        } catch {
            Self.deactivateSession()
            throw error as? RecordingStoreError == .lowStorage ? Failure.lowStorage : Failure.couldNotStart(error.localizedDescription)
        }
        Self.installTap(on: input, format: format, into: file)
        do {
            engine.prepare()
            try engine.start()
            try await store.markRecording(identity.id)
        } catch {
            input.removeTap(onBus: 0)
            engine.stop()
            _ = try? await store.finish(identity.id, file: file, interruption: "Recording could not start.")
            Self.deactivateSession()
            throw Failure.couldNotStart(error.localizedDescription)
        }
        self.engine = engine
        self.file = file
        startedAt = Date()
        current = RecordingManifest(identity: identity, state: .recording)
        observe(engine)
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                await self?.check()
            }
        }
    }

    /// Stops and saves. Returns the saved recording, or nil if nothing was recorded.
    @discardableResult
    public func stop() async -> RecordingManifest? { await end(interruption: nil) }

    private func check() async {
        guard let engine, let file else { return }
        if let error = file.error {
            await end(interruption: "Saving the audio failed (\(error.localizedDescription)). Everything before that is saved.")
        } else if let free = store.freeBytes(), free < RecordingStore.minimumFreeWhileRecording {
            await end(interruption: "This device ran low on storage, so recording stopped. Everything before that is saved.")
        } else if !engine.isRunning {
            await end(interruption: "The microphone stopped.")
        }
    }

    @discardableResult
    private func end(interruption: String?) async -> RecordingManifest? {
        guard let current, let engine, let file else { return nil }
        self.current = nil
        self.engine = nil
        self.file = nil
        startedAt = nil
        watchdog?.cancel()
        watchdog = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        let reason = interruption ?? file.error.map { "Saving the audio failed (\($0.localizedDescription))." }
        let saved = try? await store.finish(current.id, file: file, interruption: reason)
        Self.deactivateSession()
        if let saved { onEnd?(saved) }
        return saved
    }

    private func observe(_ engine: AVAudioEngine) {
        let center = NotificationCenter.default
        func on(_ name: Notification.Name, _ object: AnyObject? = nil, _ reason: @escaping @Sendable (Notification) -> String?) {
            observers.append(center.addObserver(forName: name, object: object, queue: .main) { [weak self] note in
                guard let reason = reason(note) else { return }
                Task { @MainActor in await self?.end(interruption: reason) }
            })
        }
        on(.AVAudioEngineConfigurationChange, engine) { _ in "The microphone changed, so recording stopped." }
        #if os(iOS) || os(watchOS)
        on(AVAudioSession.interruptionNotification) { note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            return raw == AVAudioSession.InterruptionType.began.rawValue
                ? "A call or another app took the microphone, so recording stopped." : nil
        }
        on(AVAudioSession.mediaServicesWereResetNotification) { _ in "The audio system restarted, so recording stopped." }
        #endif
        // A route change that leaves the engine running needs nothing; one that
        // stops it is caught by the watchdog within a second.
    }

    /// The audio system calls the tap on its own thread. Written inside a
    /// main-actor method, the closure would be bound to the main actor and
    /// Swift would stop the process at the first buffer, so it is made here,
    /// outside any actor.
    nonisolated static func installTap(on node: AVAudioNode, format: AVAudioFormat, into file: RecordingFile) {
        node.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in file.append(buffer) }
    }

    private static func activateSession() throws {
        #if os(iOS) || os(watchOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .default)
        #if os(iOS)
        try? session.setPreferredSampleRate(44_100)
        #endif
        try session.setActive(true)
        #if os(iOS)
        preferStereo(session)
        #endif
        #endif
    }

    #if os(iOS)
    /// Asks for the built-in microphones' stereo pattern, as Voice Memos
    /// records. Where the hardware cannot, the recording is mono and the sent
    /// file is still stereo (both channels the same).
    private static func preferStereo(_ session: AVAudioSession) {
        guard let mic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) else { return }
        try? session.setPreferredInput(mic)
        guard let source = mic.dataSources?.first(where: { $0.supportedPolarPatterns?.contains(.stereo) == true }) else { return }
        try? source.setPreferredPolarPattern(.stereo)
        try? mic.setPreferredDataSource(source)
        try? session.setPreferredInputOrientation(.portrait)
    }
    #endif

    private static func deactivateSession() {
        #if os(iOS) || os(watchOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}
