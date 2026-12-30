import Foundation
import HumanwareKit
import HumanwareShared
import Network
import Observation
#if os(iOS)
import UIKit
#endif

/// The app's capture: the recorder, recordings still on this side of the
/// queue, what is waiting, refused or sent, and whether this device can send
/// at all. One exists per app process, created at launch whether the app
/// opens on screen or in the background (an intent, a finished upload), so a
/// recording started from the Lock Screen is the one the Capture screen
/// shows. Every capture is saved on the device first and delivered from there
/// by the background upload session, which carries on while the app is
/// suspended. The Watch sends its own recordings; the phone gives it this
/// device's credential (`credentialChanged`).
@MainActor @Observable
public final class CaptureCenter {
    public enum Status: Equatable {
        case idle
        case sending
        /// Waiting to retry: offline, or the service is unavailable.
        case waiting
        /// No credential on this device, or the edge refused it.
        case needsEnrollment
    }

    public private(set) var pending: [QueuedCapture] = []
    public private(set) var rejected: [QueuedCapture] = []
    public private(set) var delivered: [QueuedCapture] = []
    /// Recordings saved here that the queue has not adopted yet, apart from the one being recorded.
    public private(set) var recordings: [RecordingManifest] = []
    public private(set) var status: Status = .idle
    public private(set) var enrolledDevice: String?
    /// This phone's pairing with the private network, if it has one. Video sessions sign with it; other captures do not use it.
    public private(set) var pairedDevice: PairedDevice?
    /// Last thing worth telling the owner, such as "Sent" or why saving failed.
    public private(set) var notice: String?
    /// Selected context id; nil is the default inbox.
    public var context: String?
    /// A quick action or `OpenCaptureIntent` asked for this, perhaps before any
    /// screen existed. `RootView` takes it and hands it to the Capture screen.
    public var requested: CaptureAction?

    public let environment: CaptureEnvironment
    public let recorder: VoiceRecorder
    /// Video sessions: recorded to the app's own folder and sent to the mini over the private route.
    public let video: VideoSessionCenter
    /// Called after enrolling or unenrolling, so the paired Watch gets the change.
    @ObservationIgnored private let credentialChanged: @MainActor () -> Void
    @ObservationIgnored private let pairing: PrivateNetworkPairing
    @ObservationIgnored private var uploads: BackgroundUploadSession!
    @ObservationIgnored private var delivery: CaptureDelivery!
    /// Other processes' sessions (the share extension's) the system woke this app for.
    @ObservationIgnored private var adopted: [String: (BackgroundUploadSession, CaptureDelivery)] = [:]
    @ObservationIgnored private var unauthorized = false
    @ObservationIgnored private var handingOver = false
    @ObservationIgnored private var handOverAgain = false
    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private let activity = RecordingActivity()
    @ObservationIgnored private let tones = Tones()
    /// Listens for a press on the headset while a recording runs.
    @ObservationIgnored private let headset = HeadsetPressWatch.system()
    /// The press that is stopping the recording, for the notice.
    @ObservationIgnored private var stoppingPress: HeadsetPress?
    /// The hands-free recording in progress, and what has gone wrong with it so far.
    @ObservationIgnored private var handsFree: HandsFreeReport?
    /// A hands-free recording a previous process did not finish, reported once recovered.
    @ObservationIgnored private var orphan: HandsFreeReport?
    @ObservationIgnored private var starting = false
    /// Stop was asked while a start was still trying for an audio session.
    @ObservationIgnored private var stopAsked = false
    /// The start that goes on after its intent returned.
    @ObservationIgnored private var late: Task<Void, Never>?
    /// When this process's one `CaptureCenter` was made: at launch.
    @ObservationIgnored private let launchedAt = Date()

    public init(environment: CaptureEnvironment, credentialChanged: @escaping @MainActor () -> Void = {},
                pairing: PrivateNetworkPairing? = nil) {
        self.environment = environment
        self.credentialChanged = credentialChanged
        // The pairing sits in the same Keychain access group as the credential.
        self.pairing = pairing ?? PrivateNetworkPairing(
            configuration: environment.configuration, device: environment.device,
            store: KeychainPairingStore(accessGroup: environment.configuration.keychainGroup))
        recorder = VoiceRecorder(store: environment.recordings)
        // Video reads the pairing at send time from the one store the pairing screen writes.
        video = VideoSessionCenter(directory: VideoSessionCenter.defaultDirectory(),
                                   identifier: (Bundle.main.bundleIdentifier ?? "humanware") + ".video-uploads",
                                   clientLabel: environment.configuration.clientLabel, pairing: self.pairing.store)
        recorder.stopsAfterSilence = true
        recorder.stopGrace = Self.stopGrace
        enrolledDevice = (try? environment.credentials.load())?.device
        pairedDevice = self.pairing.current()
        (uploads, delivery) = environment.delivery(.app, onChange: { [weak self] in await self?.delivered($0) })
        recorder.onEnd = { [weak self] manifest in self?.recordingEnded(manifest) }
        activity.onLost = { [weak self] state in
            self?.fault(HandsFreeReport.Fault(step: "The Live Activity ended while recording (state \(state)); recording continued"))
        }
        orphan = HandsFreeReport.takeKept()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in self?.send() }
        }
        monitor.start(queue: .global(qos: .utility))
        // A Live Activity left by a process that died while recording: that
        // recording is recovered below, as interrupted.
        activity.endAll()
        // Recovery at launch, on screen or in the background: anything a crash,
        // a kill or a reboot left behind is reconciled, encoded and sent, and
        // the upload session is reconciled with the tasks the system still holds.
        handOverRecordings()
        video.launch()
    }


    // MARK: - Recording

    #if os(iOS)
    @ObservationIgnored private let keyboardSpeech = KeyboardSpeech()
    @ObservationIgnored private var importingKeyboard = false

    func keyboardHandoff() async -> CaptureAction? {
        guard !importingKeyboard, let bridge = KeyboardBridge.current else { return nil }
        importingKeyboard = true
        defer { importingKeyboard = false }
        do {
            try bridge.cleanExpired()
            for (file, note) in try bridge.pendingNotes() {
                guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { continue }
                try await environment.queue.enqueue(CaptureDraft(.note(note.text), context: context, capturedAt: note.date), id: id)
                try FileManager.default.removeItem(at: file)
                send()
            }
            guard let request = try bridge.available(), request.action != .dictate else { return nil }
            try bridge.signal(request.id, cancel: true)
            return CaptureAction(rawValue: request.action.rawValue)
        } catch {
            notice = "Keyboard handoff failed. Reopen the app to retry."
            return nil
        }
    }

    public func startKeyboard() throws {
        guard !starting, !recorder.isRecording, !video.isRecording else {
            throw CaptureIntentError("Stop recording first.")
        }
        try keyboardSpeech.start()
    }
    #endif

    /// Starts recording from the app's button. Throws with a message for the
    /// owner when the microphone or storage refuses; nothing shows as
    /// recording then.
    public func startRecording() async throws {
        _ = try await start(nil)
    }

    /// Starts recording for the recording intent (Siri, Shortcuts, the Action
    /// button, the controls), on screen or not. A failure known before this
    /// returns throws a one-sentence `CaptureIntentError` for Siri; every
    /// failure plays the failure tone and queues one diagnostic note. Returns
    /// false if a recording was already running or starting.
    public func startHandsFree(_ request: HandsFreeRequest) async throws -> Bool {
        do {
            return try await start(request)
        } catch let error as CaptureIntentError {
            throw error
        } catch {
            throw CaptureIntentError(Self.sentence(for: error))
        }
    }

    /// How long a start waits before each further try at an audio session
    /// the system refused while the intent runs: five tries in 2.5 s.
    static let promptRetries: [Duration] = [.milliseconds(250), .milliseconds(500), .milliseconds(750), .seconds(1)]
    /// The same once the intent has returned, after `lateDelay`: five more
    /// tries, the last 8 s after it returned.
    static let lateRetries: [Duration] = [.seconds(1), .milliseconds(1500), .seconds(2), .seconds(3)]
    static let lateDelay: Duration = .milliseconds(500)
    /// How long a recording Siri interrupted waits for "Stop … log" to arrive.
    static let stopGrace: Duration = .seconds(12)

    /// The Live Activity is requested first, then the microphone: Apple
    /// requires an audio-recording intent to start a Live Activity when it
    /// begins recording, and the request is made while the intent's
    /// permission to start one from the background is fresh. If it cannot
    /// start, recording goes on (no words are lost) and a hands-free
    /// recording reports it. The start tone plays once audio is on disk.
    ///
    /// With the app not in front the audio system has refused the session
    /// when Siri ran the start, and granted it seconds later to the Action
    /// button. Why is not documented; that Siri still holds the audio while
    /// the intent runs is an inference. So that start tries again while the
    /// intent runs and, still refused, returns and keeps trying (`startLate`),
    /// in case Siri lets go only once the intent has returned.
    private func start(_ request: HandsFreeRequest?) async throws -> Bool {
        // Siri asked to start while a recording ran: Siri interrupted that
        // one to listen, and it ends as interrupted before the new one starts.
        if recorder.isWaitingForStop, !starting { await recorder.endWait() }
        #if os(iOS)
        guard !keyboardSpeech.active else { throw CaptureIntentError("Finish keyboard dictation first.") }
        #endif
        guard !recorder.isRecording, !starting else { return false }
        // The microphone is the camera's while a video session records.
        if video.isRecording { throw CaptureIntentError("A video session is recording. Stop it first.") }
        starting = true
        stopAsked = false
        let identity = environment.newRecording(context: context)
        // The recording intent runs with the app not in front, where iOS
        // refuses a session that would silence other audio; that start mixes.
        let background = request != nil && !Self.isInFront
        let asked = request?.asked ?? Date()
        var report = request.map(newReport)
        report?.recording = identity.sequenceKey
        report?.session = background ? "mixes with other audio" : "exclusive"
        do {
            try activity.start(startedAt: Date())
        } catch {
            report?.faults.append(.init(step: "Starting the Live Activity (recording went on without it)", error: error))
        }
        do {
            try await recorder.start(identity, mixing: background, retryAfter: background ? Self.promptRetries : [], since: asked)
        } catch {
            report?.sessionTries = recorder.sessionTries
            if background, recorder.sessionRefused, !stopAsked, var report {
                report.returnedWithout = Date().timeIntervalSince(asked)
                startLate(identity, report, asked: asked)
                return true
            }
            starting = false
            activity.end()
            if let report { failed(report, error) }
            throw error
        }
        starting = false
        report?.sessionTries = recorder.sessionTries
        began(identity, report)
        if stopAsked { await stopRecording() }
        return true
    }

    /// The intent has returned without a recording. Tries for a few seconds
    /// more with the Live Activity still up, then records or fails for good.
    private func startLate(_ identity: CaptureIdentity, _ report: HandsFreeReport, asked: Date) {
        let work = BackgroundWork("Start recording")
        late = Task {
            var report = report
            try? await Task.sleep(for: Self.lateDelay)
            do {
                // Stop cancels this task: the waits end and the last refusal is thrown.
                try Task.checkCancellation()
                try await recorder.start(identity, mixing: !Self.isInFront, retryAfter: Self.lateRetries, since: asked)
                report.sessionTries = (report.sessionTries ?? []) + recorder.sessionTries
                starting = false
                began(identity, report)
                if stopAsked { await stopRecording() }
            } catch {
                report.sessionTries = (report.sessionTries ?? []) + recorder.sessionTries
                if stopAsked { report.faults.append(.init(step: "Stop was asked before an audio session was granted")) }
                starting = false
                activity.end()
                failed(report, error)
            }
            late = nil
            work.end()
        }
    }

    /// The recorder runs: everything a start does after that.
    private func began(_ identity: CaptureIdentity, _ report: HandsFreeReport?) {
        notice = nil
        stoppingPress = nil
        headset.begin { [weak self] press in self?.pressed(press) }
        if let startedAt = recorder.startedAt { activity.update(startedAt: startedAt) }
        if var report {
            report.started(input: recorder.input, setupFallback: recorder.setupFallback, route: Self.conditions())
            self.handsFree = report
            HandsFreeReport.keep(report)
        }
        // The start tone waits for the first audio on disk, as the button's red does.
        tones.playStarted(recorder, id: identity.id, canRelease: canReleaseTones)
        // The place is looked up only after the recording is committed, and it
        // never delays saving or delivery: if it arrives after the recording
        // was handed to the queue, it is dropped.
        let store = environment.recordings
        Task {
            if let location = await LocationProvider.current(timeout: .seconds(10)) {
                await store.setLocation(location, for: identity.id)
            }
        }
    }

    /// A hands-free start failed for good: the failure tone, then one
    /// diagnostic note that says whether the tone was heard.
    private func failed(_ report: HandsFreeReport, _ error: any Error) {
        var report = report
        report.failedToStart(recorder.startError ?? error, setupFallback: recorder.setupFallback)
        notice = Self.sentence(for: error)
        Task {
            report.failureTone = await sound(.failed)
            send(report)
        }
    }

    /// Stop means saved on this device; delivery starts after (see `init`).
    public func stopRecording() async {
        #if os(iOS)
        if keyboardSpeech.active { keyboardSpeech.cancel(); return }
        #endif
        if starting {
            stopAsked = true
            late?.cancel()
        }
        if await recorder.stop() == nil {
            activity.end()
            headset.end()
            notice = "Nothing was recorded."
        }
    }

    /// A press on the headset stops the recording the way Stop does.
    private func pressed(_ press: HeadsetPress) {
        guard recorder.isRecording else { headset.end(); return }
        stoppingPress = press
        Task { await stopRecording() }
    }

    private func recordingEnded(_ manifest: RecordingManifest) {
        activity.end()
        headset.end()
        let interrupted = manifest.state != .saved
        notice = interrupted ? "Recording interrupted. What was recorded is saved on this device."
            : recorder.stoppedForSilence ? "Saved on this device after a minute of silence"
            : stoppingPress.map { "Saved on this device after \($0.notice)" } ?? "Saved on this device"
        stoppingPress = nil
        if let report = handsFree {
            handsFree = nil
            HandsFreeReport.keep(nil)
            if let report = report.ended(manifest, endDetail: recorder.endDetail) { send(report) }
        }
        playTone(interrupted ? .failed : .saved)
        handOverRecordings()
    }

    /// A fault in the running hands-free recording: kept, and reported once
    /// when it ends (or at the next launch, if the process does not survive).
    private func fault(_ fault: HandsFreeReport.Fault) {
        guard handsFree != nil else { return }
        handsFree?.faults.append(fault)
        HandsFreeReport.keep(handsFree)
    }

    // MARK: - Hands-free diagnostics

    private func newReport(_ request: HandsFreeRequest) -> HandsFreeReport {
        var report = HandsFreeReport(startedAt: request.asked, os: ProcessInfo.processInfo.operatingSystemVersionString,
                                     app: environment.configuration.clientLabel, atStart: Self.conditions())
        report.processAge = request.asked.timeIntervalSince(launchedAt)
        report.startedBy = request.startedBy
        return report
    }

    private static var isInFront: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState == .active
        #else
        true
        #endif
    }

    /// Queues the report as one text note marked `diagnostic`, then sends.
    private func send(_ report: HandsFreeReport) {
        let text = report.text(now: Self.conditions())
        Task {
            _ = try? await environment.queue.enqueue(CaptureDraft(.note(text), context: "diagnostic"))
            await refresh()
            send()
        }
    }

    /// The previous process died during a hands-free recording: report it
    /// once, with what was recovered. Runs after recovery at launch.
    private func reportOrphan() async {
        guard let report = orphan else { return }
        orphan = nil
        send(await report.orphaned(queue: environment.queue, recordings: environment.recordings))
    }

    private static func conditions() -> HandsFreeReport.Conditions {
        #if os(iOS)
        let app = switch UIApplication.shared.applicationState {
        case .active: "active"
        case .inactive: "inactive"
        case .background: "background"
        @unknown default: "unknown"
        }
        return .now(app: app, protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable,
                    liveActivitiesEnabled: RecordingActivity.areEnabled)
        #else
        return .init(inputs: [], outputs: [], protectedDataAvailable: true, liveActivitiesEnabled: false)
        #endif
    }

    /// One sentence Siri can speak for a recording that did not start.
    static func sentence(for error: any Error) -> String {
        switch error as? VoiceRecorder.Failure {
        case .microphoneDenied: "Recording didn't start because the microphone is turned off for this app in Settings."
        case .lowStorage: "Recording didn't start because this iPhone is almost out of storage."
        case .storageLocked: "Recording didn't start because this iPhone hasn't been unlocked since it restarted."
        case .couldNotStart(let detail): HandsFreeReport.sentence("Recording didn't start: " + detail)
        case nil: HandsFreeReport.sentence("Recording didn't start: " + error.localizedDescription)
        }
    }

    private func playTone(_ tone: CueTone) {
        Task { _ = await sound(tone) }
    }

    /// When a tone the audio system refused is tried again: 1.2 s and 3 s later.
    static let toneRetries: [Duration] = [.milliseconds(1200), .milliseconds(1800)]

    /// Plays a tone, and tries again when the audio system refuses it, as it
    /// may while Siri has the audio: after a failed start and after a stop
    /// asked of Siri. Returns what happened, for the diagnostic. A tone never
    /// takes the audio session from a start in progress, and never plays late
    /// into a recording that started meanwhile.
    private func sound(_ tone: CueTone) async -> String {
        var waited = Duration.zero, waits = Self.toneRetries[...]
        while true {
            guard !starting else { return "not played (a recording was starting)" }
            guard let silence = tones.play(tone, recording: recorder.isRecording, canRelease: canReleaseTones) else {
                return waited == .zero ? "played" : "played \(waited.formatted(.units(allowed: [.seconds, .milliseconds], width: .narrow))) late"
            }
            guard case .refused = silence, let wait = waits.popFirst() else { return "not played (\(silence.text))" }
            try? await Task.sleep(for: wait)
            waited += wait
            guard !recorder.isRecording, !starting else { return "not played (\(silence.text)); a recording started before it could be tried again" }
        }
    }

    /// The tones' playback session may close only while nothing records or starts.
    private var canReleaseTones: @MainActor () -> Bool {
        { [weak self] in
            guard let self else { return true }
            return !self.recorder.isRecording && !self.starting
        }
    }

    /// Encodes and hands finished recordings to the queue, then sends. Run at
    /// launch (including a background launch), after a recording ends, on
    /// each background wake for uploads, and when the app comes forward: an
    /// encode cut short by suspension or a kill starts again from the saved audio.
    public func handOverRecordings(now: Bool = false) {
        if handingOver { handOverAgain = true; return }
        handingOver = true
        Task {
            let work = BackgroundWork("Prepare recording to send")
            repeat {
                handOverAgain = false
                await environment.reconcileRecordings()
            } while handOverAgain
            handingOver = false
            await reportOrphan()
            await refresh()
            await deliver(now: now)
            work.end()
        }
    }

    // MARK: - Captures

    /// Queues a capture durably, then starts delivery. Returns false when it
    /// could not be saved. A mark takes the place of the selected context,
    /// and `capturedAt` is when it happened: for a photo, when it was taken.
    @discardableResult
    public func capture(_ content: CaptureDraft.Content, note: String? = nil, mark: CaptureMark? = nil,
                        capturedAt: Date = Date()) async -> Bool {
        do {
            try await environment.queue.enqueue(CaptureDraft(content, note: note, context: mark?.rawValue ?? context,
                                                             capturedAt: capturedAt))
            notice = nil
        } catch {
            notice = "Not saved: \(error.localizedDescription)"
            return false
        }
        await refresh()
        send()
        return true
    }

    /// Hands waiting captures to the background session. `now` is for the
    /// owner's presence (the app came forward, Retry, enrollment): a retry
    /// waiting out its backoff goes at once and a refused credential is tried
    /// again. Without it nothing is sent while the credential stands refused.
    public func send(now: Bool = false) {
        Task { await deliver(now: now) }
    }

    private func deliver(now: Bool) async {
        await delivery.send(now: now) // reports through `delivered`
    }

    /// After every dispatch, in the foreground or on a background wake.
    private func delivered(_ result: DispatchResult) async {
        unauthorized = result.unauthorized
        await refresh()
    }

    /// The system woke the app for a background session's events. The app's
    /// own session is already listening; the share extension's is opened here
    /// so its events are recorded. `done` is the system's handler, called once
    /// they are.
    public func handleBackgroundEvents(session identifier: String, done: @escaping @Sendable () -> Void) {
        // Video sessions have their own upload session, apart from the capture queue's.
        if identifier == video.uploadIdentifier {
            video.handleBackgroundEvents(done: done)
            return
        }
        handOverRecordings()
        if identifier == uploads.identifier {
            uploads.whenEventsFinish(done)
            return
        }
        guard let uploader = environment.uploader(forSession: identifier) else { done(); return }
        if adopted[identifier] == nil {
            let opened = environment.delivery(uploader, onChange: { [weak self] in await self?.delivered($0) })
            adopted[identifier] = opened
            Task { await opened.1.start() }
        }
        adopted[identifier]?.0.whenEventsFinish(done)
    }

    public func refresh() async {
        let active = recorder.current?.id
        let before = Set(delivered.map(\.id)), waiting = Set(pending.map(\.id))
        recordings = await environment.recordings.list().filter { $0.id != active }
        pending = (try? await environment.queue.pending()) ?? []
        rejected = (try? await environment.queue.rejected()) ?? []
        delivered = (try? await environment.queue.delivered()) ?? []
        // Only what this screen saw waiting, so the backup list never reads as news.
        let sent = delivered.filter { !before.contains($0.id) && waiting.contains($0.id) }.count
        if sent > 0 { notice = sent == 1 ? "Sent" : "Sent \(sent)" }
        status = unauthorized ? .needsEnrollment
            : pending.isEmpty ? .idle
            : pending.contains { $0.lastError != nil } ? .waiting
            : .sending
    }

    /// Retry from the list: a refused item goes back in line; anything waiting is tried now.
    public func retry(_ row: RecordingRow) async {
        switch row.source {
        case .recording: handOverRecordings()
        case .queued(let id):
            if rejected.contains(where: { $0.id == id }) { try? await environment.queue.retry(id) }
            await refresh()
            send(now: true)
        }
    }

    /// Deletes an original from this device. The screen asks first.
    public func delete(_ source: RecordingRow.Source) async {
        switch source {
        case .recording(let id): try? await environment.recordings.discard(id)
        case .queued(let id): try? await environment.queue.discard(id)
        }
        await refresh()
    }

    /// The list on the Capture screen, newest first: saved, waiting, refused,
    /// and sent within the backup window.
    public var recordingRows: [RecordingRow] {
        RecordingRow.list(recordings: recordings, playable: environment.recordings.playableURL,
                          queued: pending + rejected + delivered, payload: environment.queue.payloadURL)
    }

    /// Captures other than recordings that the service refused.
    public var refusedNotes: [QueuedCapture] { rejected.filter { $0.kind != .audio } }

    /// Stores the credential from a scanned or pasted enrollment code and resumes delivery.
    public func enroll(code: String) throws {
        let host = environment.configuration.captureURL.host() ?? ""
        let payload = try EnrollmentPayload.parse(code, captureHost: host)
        try environment.credentials.save(DeviceCredential(payload))
        enrolledDevice = payload.device
        status = .idle
        credentialChanged()
        send(now: true)
    }

    /// Removes the credential from this device. Revoking it at the edge is the owner's separate step.
    public func unenroll() throws {
        try environment.credentials.remove()
        credentialChanged()
        enrolledDevice = nil
        status = .needsEnrollment
    }
}

extension CaptureCenter {
    /// Reads a scanned or pasted pairing link and checks it names this build's private host. Throws for the owner's sentence (`pairingSentence`).
    public func pairingProposal(for text: String) throws -> PairingProposal { try pairing.proposal(for: text) }

    /// Pairs this phone, once the owner has confirmed the proposal. Video sessions that were waiting for a pairing start to send; no other capture is rerouted.
    public func pair(_ proposal: PairingProposal) async throws {
        pairedDevice = try await pairing.pair(proposal)
        await video.refresh()
        video.send()
    }

    /// Removes the pairing from this phone. Revoking it is the owner's separate step on the Devices page.
    public func forgetPairing() throws {
        try pairing.forget()
        pairedDevice = nil
        Task { await video.refresh() }
    }

    public func pairingSentence(for error: Error) -> String { pairing.sentence(for: error) }
}

/// The intents and the Home Screen quick actions reach the app through this.
extension CaptureCenter: CaptureControlling {
    public func open(_ action: CaptureAction) { requested = action }
}

/// Asks iOS for time to finish preparing a recording after the app leaves the
/// screen. If time runs out, the next launch finishes the job.
@MainActor
final class BackgroundWork {
    #if os(iOS)
    private var task = UIBackgroundTaskIdentifier.invalid
    #endif

    init(_ name: String) {
        #if os(iOS)
        task = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in self?.end() }
        #endif
    }

    func end() {
        #if os(iOS)
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
        #endif
    }
}
