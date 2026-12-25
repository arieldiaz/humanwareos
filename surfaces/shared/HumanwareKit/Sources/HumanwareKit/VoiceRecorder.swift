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
///
/// A Bluetooth or wired headset's microphone is used when the system offers
/// one (AirPods over Bluetooth HFP; on the iPhone in high quality where iOS
/// has it); otherwise the built-in microphones, in stereo on the iPhone. The
/// iPhone asks for the headset as its input; watchOS has no call for that
/// (`setPreferredInput` is unavailable there), so the Watch takes the headset
/// only if watchOS routes it, and otherwise falls back and says why
/// (`setupFallback`). The file is written at whatever rate and channel count
/// the microphone delivers. A headset connecting or disconnecting
/// mid-recording is a microphone change, so it ends the recording as
/// interrupted rather than switching microphones.
///
/// A recording started while the app is not in front (the recording intent)
/// uses a session that mixes with other audio. iOS refuses a session that
/// would silence other apps from the background (`cannotInterruptOthers`,
/// 560557684), which is what every such start got on a phone. The mixing
/// session has been refused there too (`cannotStartPlaying`, 561015905) when
/// Siri ran the start, so that start tries again for as long as its caller
/// allows (`retryAfter`) and keeps every try for the diagnostic (`sessionTries`).
///
/// Asking Siri to stop interrupts the recording before the stop arrives,
/// because Siri takes the microphone to listen. With `stopGrace` set, a
/// recording the audio system interrupts waits that long for Stop and is then
/// saved as stopped; with no Stop it ends as interrupted, as before. Nothing
/// is recorded while it waits and nothing resumes.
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
    /// Ends a recording as a normal Stop after `SilenceDetector.limit` seconds
    /// with no speech. Off unless the app turns it on.
    @ObservationIgnored public var stopsAfterSilence = false
    /// Whether the last recording was stopped by `stopsAfterSilence`.
    public private(set) var stoppedForSilence = false
    /// The microphone of the recording in progress, or of the last one.
    public private(set) var input: AudioInput?
    /// Why the preferred microphone setup was not used, when it failed and
    /// the built-in microphones were used instead. For diagnostics.
    public private(set) var setupFallback: String?
    /// The underlying error of the last start that failed, for diagnostics.
    public private(set) var startError: (any Error)?
    /// What the audio system reported when the last recording was
    /// interrupted (notification and its keys), for diagnostics.
    public private(set) var endDetail: String?
    /// Every try at the audio session in the last start, for diagnostics.
    public private(set) var sessionTries: [SessionTry] = []
    /// Whether the last start failed because the audio session was refused.
    public private(set) var sessionRefused = false
    /// How long a recording the audio system interrupted waits for Stop
    /// before it ends as interrupted. Zero, the default, does not wait.
    @ObservationIgnored public var stopGrace: Duration = .zero

    public let store: RecordingStore
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var file: RecordingFile?
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    @ObservationIgnored private var silence: SilenceWatch?
    /// Set while an interrupted recording waits for Stop: when and why it was interrupted.
    @ObservationIgnored private var heldSince: Date?
    @ObservationIgnored private var heldReason: String?
    @ObservationIgnored private var hold: Task<Void, Never>?

    #if os(watchOS)
    static let maximumChannels = 1
    #else
    static let maximumChannels = 2
    #endif

    public init(store: RecordingStore) { self.store = store }

    public var isRecording: Bool { current != nil }

    /// Saved seconds so far, read from the file.
    public var savedDuration: TimeInterval { file?.duration ?? 0 }

    /// `mixing` is for a start while the app is not in front: the session
    /// plays alongside other apps' audio, lowered, instead of silencing it.
    /// Only the iPhone's session uses it. `retryAfter` is how long to wait
    /// before each further try when the audio system refuses the session;
    /// empty, the default, is one try. `since` is when the start was asked
    /// for, which `sessionTries` are timed from.
    public func start(_ identity: CaptureIdentity, mixing: Bool = false, retryAfter: [Duration] = [],
                      since: Date = Date()) async throws {
        guard current == nil, engine == nil else { return }
        startError = nil
        sessionTries = []
        sessionRefused = false
        do {
            try await begin(identity, mixing: mixing, retryAfter: retryAfter, since: since)
        } catch {
            if startError == nil { startError = error }
            throw error
        }
    }

    private func begin(_ identity: CaptureIdentity, mixing: Bool, retryAfter: [Duration], since: Date) async throws {
        // Storage first: before the first unlock nothing can be saved, and the
        // microphone (and its indicator) must not start for a recording that cannot be kept.
        do { try await store.checkWritable() } catch { startError = error; throw Failure.storageLocked }
        guard await AVAudioApplication.requestRecordPermission() else { throw Failure.microphoneDenied }
        if let free = store.freeBytes(), free < RecordingStore.minimumFreeToStart { throw Failure.lowStorage }
        do {
            setupFallback = try await Self.retrying(after: retryAfter) {
                try Self.activateSession(mixing: mixing) { setup, error in
                    self.sessionTries.append(SessionTry(after: Date().timeIntervalSince(since), setup: setup, error: error))
                }
            }
        } catch {
            startError = error
            sessionRefused = true
            throw Failure.couldNotStart(error.localizedDescription)
        }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            Self.deactivateSession()
            throw Failure.couldNotStart("No microphone is available.")
        }
        let channels = min(Int(format.channelCount), Self.maximumChannels)
        let port = Self.currentInputPort()
        let source = AudioInput(portType: port?.type, name: port?.name, sampleRate: format.sampleRate, channels: channels)
        let file: RecordingFile
        do {
            file = try await store.begin(identity, sampleRate: format.sampleRate, channels: channels, input: source)
        } catch {
            startError = error
            Self.deactivateSession()
            throw error as? RecordingStoreError == .lowStorage ? Failure.lowStorage : Failure.couldNotStart(error.localizedDescription)
        }
        let silence = stopsAfterSilence ? SilenceWatch() : nil
        Self.installTap(on: input, format: format, into: file, silence: silence)
        do {
            engine.prepare()
            try engine.start()
            try await store.markRecording(identity.id)
        } catch {
            startError = error
            input.removeTap(onBus: 0)
            engine.stop()
            _ = try? await store.finish(identity.id, file: file, interruption: "Recording could not start.")
            Self.deactivateSession()
            throw Failure.couldNotStart(error.localizedDescription)
        }
        run(identity, engine: engine, file: file, input: source, silence: silence)
    }

    /// Everything after the engine runs and the manifest says recording:
    /// from here an interruption ends the recording. Separate so a test can
    /// drive it with an engine that needs no microphone.
    func run(_ identity: CaptureIdentity, engine: AVAudioEngine, file: RecordingFile, input: AudioInput?,
             silence: SilenceWatch?) {
        self.engine = engine
        self.file = file
        self.input = input
        self.silence = silence
        stoppedForSilence = false
        endDetail = nil
        startedAt = Date()
        current = RecordingManifest(identity: identity, state: .recording, input: input)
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
    public func stop() async -> RecordingManifest? {
        if let heldSince, let endDetail {
            self.endDetail = endDetail + String(format: "; Stop came %.1f s later, so it was saved as stopped", Date().timeIntervalSince(heldSince))
        }
        return await end(interruption: nil)
    }

    /// The audio system interrupted the recording. With no `stopGrace` it ends
    /// here; otherwise it waits that long for Stop, with nothing recorded
    /// meanwhile, and then ends as interrupted. Separate so a test can drive it.
    func interrupted(_ reason: String, detail: String) async {
        guard current != nil, hold == nil else { return }
        endDetail = detail
        guard stopGrace > .zero else {
            await end(interruption: reason)
            return
        }
        heldSince = Date()
        heldReason = reason
        let grace = stopGrace
        hold = Task { [weak self] in
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled, let self, self.hold != nil else { return }
            self.endDetail = detail + "; no Stop came in the \(grace.formatted(.units(allowed: [.seconds], width: .narrow))) after it"
            await self.end(interruption: reason)
        }
    }

    /// Whether an interrupted recording is waiting for Stop.
    public var isWaitingForStop: Bool { hold != nil }

    /// Ends a recording that waits for Stop as interrupted now, because
    /// another recording is about to start.
    public func endWait() async {
        guard hold != nil, let heldReason else { return }
        await end(interruption: heldReason)
    }

    private func check() async {
        // An interrupted recording that waits for Stop has no running engine, and that is not news.
        guard hold == nil else { return }
        guard let engine, let file else { return }
        if let error = file.error {
            await end(interruption: "Saving the audio failed (\(error.localizedDescription)). Everything before that is saved.")
        } else if let free = store.freeBytes(), free < RecordingStore.minimumFreeWhileRecording {
            await end(interruption: "This device ran low on storage, so recording stopped. Everything before that is saved.")
        } else if !engine.isRunning {
            endDetail = "AVAudioEngine stopped running"
            await end(interruption: "The microphone stopped.")
        } else if silence?.isElapsed == true {
            stoppedForSilence = true
            await end(interruption: nil)
        }
    }

    @discardableResult
    private func end(interruption: String?) async -> RecordingManifest? {
        guard let current, let engine, let file else { return nil }
        self.current = nil
        self.engine = nil
        self.file = nil
        startedAt = nil
        silence = nil
        watchdog?.cancel()
        watchdog = nil
        hold?.cancel()
        hold = nil
        heldSince = nil
        heldReason = nil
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
        func on(_ name: Notification.Name, _ object: AnyObject? = nil, held: Bool = false,
                _ reason: @escaping @Sendable (Notification) -> String?) {
            observers.append(center.addObserver(forName: name, object: object, queue: .main) { [weak self] note in
                guard let reason = reason(note) else { return }
                let detail = Self.describe(note)
                Task { @MainActor in
                    // While an interrupted recording waits for Stop, what follows the
                    // interruption (the route changing under Siri) decides nothing.
                    guard let self, self.current != nil, self.hold == nil else { return }
                    if held {
                        await self.interrupted(reason, detail: detail)
                    } else {
                        self.endDetail = detail
                        await self.end(interruption: reason)
                    }
                }
            })
        }
        on(.AVAudioEngineConfigurationChange, engine) { _ in "The microphone changed, so recording stopped." }
        #if os(iOS) || os(watchOS)
        on(AVAudioSession.interruptionNotification, held: true) { note in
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
    nonisolated static func installTap(on node: AVAudioNode, format: AVAudioFormat, into file: RecordingFile,
                                       silence: SilenceWatch? = nil) {
        node.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
            file.append(buffer)
            silence?.observe(buffer)
        }
    }

    /// A notification's name and user info, for diagnostics.
    nonisolated static func describe(_ note: Notification) -> String {
        let info = (note.userInfo ?? [:]).map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ", ")
        return note.name.rawValue + (info.isEmpty ? "" : " (" + info + ")")
    }

    /// Runs `body` until it succeeds, waiting `waits[n]` before try `n + 2`;
    /// throws the last error once the waits are used up or the task is cancelled.
    static func retrying<T>(after waits: [Duration], _ body: @MainActor () throws -> T) async throws -> T {
        var waits = waits[...]
        while true {
            do {
                return try body()
            } catch {
                guard let wait = waits.popFirst(), (try? await Task.sleep(for: wait)) != nil else { throw error }
            }
        }
    }

    /// Activates the audio session for recording. Returns why the headset
    /// setup was abandoned for the built-in microphones, if it was. `tried`
    /// gets each setup that reached the audio system, with its error if refused.
    private static func activateSession(mixing: Bool, tried: (String, (any Error)?) -> Void) throws -> String? {
        #if os(iOS) || os(watchOS)
        let kind = mixing ? "mixing" : "exclusive"
        var fallback: String?
        do {
            switch try activateHeadset(mixing: mixing) {
            case .active:
                tried("headset microphone, \(kind)", nil)
                return nil
            case .absent(let why): fallback = why
            }
        } catch {
            tried("headset microphone, \(kind)", error)
            let error = error as NSError
            fallback = "Headset microphone setup failed (\(error.domain) \(error.code): \(error.localizedDescription)); used the \(builtIn)."
            try? AVAudioSession.sharedInstance().setActive(false)
        }
        do {
            try activateBuiltIn(mixing: mixing)
        } catch {
            tried("\(builtIn), \(kind)", error)
            throw error
        }
        tried("\(builtIn), \(kind)", nil)
        return fallback
        #else
        return nil
        #endif
    }

    #if os(iOS)
    nonisolated static let builtIn = "built-in microphones"
    #else
    nonisolated static let builtIn = "Watch's microphone"
    #endif

    /// Why a connected Bluetooth headset is not the microphone when the audio
    /// system offered no headset input; nil when no Bluetooth headset is
    /// connected either. Only for the diagnostic.
    nonisolated static func headsetNotOffered(offered: [String], bluetoothOutputs: [String]) -> String? {
        guard !bluetoothOutputs.isEmpty else { return nil }
        let inputs = offered.isEmpty ? "none" : offered.joined(separator: ", ")
        return "\(bluetoothOutputs.joined(separator: ", ")) connected, but no headset microphone was offered (offered: \(inputs)); used the \(builtIn)."
    }

    #if os(iOS) || os(watchOS)
    static let headsetPorts: [AVAudioSession.Port] = [.bluetoothHFP, .headsetMic, .bluetoothLE]
    static let bluetoothOutputs: [AVAudioSession.Port] = [.bluetoothHFP, .bluetoothA2DP, .bluetoothLE]
    /// What lets a session start with the app not in front: other apps'
    /// audio plays on, lowered while this records, instead of being silenced.
    static let mixingOptions: AVAudioSession.CategoryOptions = [.mixWithOthers, .duckOthers]

    private enum HeadsetSetup {
        case active
        /// Nothing was activated: no headset microphone is offered, with why if a headset seems to be there.
        case absent(String?)
    }

    /// Records from a connected Bluetooth or wired headset: play-and-record,
    /// so Bluetooth HFP inputs are offered (watchOS from 11), with Bluetooth
    /// high-quality recording where iOS has it (it falls back to HFP when the
    /// headset cannot). The iPhone asks for the headset as its input; watchOS
    /// cannot be asked, so there the route decides. Throws when the headset is
    /// offered but not routed as the input.
    private static func activateHeadset(mixing: Bool) throws -> HeadsetSetup {
        let session = AVAudioSession.sharedInstance()
        #if os(iOS)
        var options: AVAudioSession.CategoryOptions = [.allowBluetoothHFP]
        if #available(iOS 26.0, *) { options.insert(.bluetoothHighQualityRecording) }
        #else
        guard #available(watchOS 11.0, *) else { return .absent(nil) }
        var options: AVAudioSession.CategoryOptions = [.allowBluetoothHFP]
        #endif
        if mixing { options.formUnion(mixingOptions) }
        try session.setCategory(.playAndRecord, mode: .default, options: options)
        let offered = session.availableInputs ?? []
        guard let headset = offered.first(where: { headsetPorts.contains($0.portType) }) else {
            #if os(watchOS)
            let bluetooth = session.currentRoute.outputs.filter { bluetoothOutputs.contains($0.portType) }.map(\.diagnostic)
            return .absent(headsetNotOffered(offered: offered.map(\.diagnostic), bluetoothOutputs: bluetooth))
            #else
            return .absent(nil)
            #endif
        }
        #if os(iOS)
        try session.setPreferredInput(headset)
        #endif
        // Apple suggests this with high-quality recording, so a ringtone does not interrupt it.
        try? session.setPrefersNoInterruptionsFromSystemAlerts(true)
        try session.setActive(true)
        guard session.currentRoute.inputs.contains(where: { $0.uid == headset.uid }) else {
            let routed = session.currentRoute.inputs.map(\.diagnostic).joined(separator: ", ")
            throw CocoaError(.featureUnsupported, userInfo: [
                NSLocalizedDescriptionKey: "the system did not route \(headset.diagnostic) as the input (routed: \(routed.isEmpty ? "none" : routed))",
            ])
        }
        return .active
    }

    /// The built-in microphones: record-only, exactly as before headsets were
    /// used. Record-only cannot mix, so a mixing session is play-and-record.
    private static func activateBuiltIn(mixing: Bool) throws {
        let session = AVAudioSession.sharedInstance()
        if mixing {
            try session.setCategory(.playAndRecord, mode: .default, options: mixingOptions)
        } else {
            try session.setCategory(.record, mode: .default)
        }
        #if os(iOS)
        try? session.setPreferredSampleRate(44_100)
        #endif
        try session.setActive(true)
        #if os(iOS)
        preferStereo(session)
        #endif
    }
    #endif

    private static func currentInputPort() -> (type: String, name: String)? {
        #if os(iOS) || os(watchOS)
        AVAudioSession.sharedInstance().currentRoute.inputs.first.map { ($0.portType.rawValue, $0.portName) }
        #else
        nil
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
        try? AVAudioSession.sharedInstance().setPrefersNoInterruptionsFromSystemAlerts(false)
        #endif
    }
}
