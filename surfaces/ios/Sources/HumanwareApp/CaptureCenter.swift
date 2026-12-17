import Foundation
import HumanwareKit
import HumanwareShared
import Network
import Observation
#if os(iOS)
import AVFAudio
import UIKit
#endif

/// The app's capture: the recorder, recordings still on this side of the
/// queue, what is waiting, refused or sent, and whether this device can send
/// at all. One exists per app process, created at launch whether the app
/// opens on screen or in the background (an intent, a finished upload, a
/// Watch transfer), so a recording started from the Lock Screen is the one the
/// Capture screen shows. Every capture is saved on the device first and
/// delivered from there by the background upload session, which carries on
/// while the app is suspended. Recordings from the Watch arrive through
/// `watchInbox` and join the same queue.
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
    /// Last thing worth telling the owner, such as "Sent" or why saving failed.
    public private(set) var notice: String?
    /// Selected context id; nil is the default inbox.
    public var context: String?
    /// A quick action or `OpenCaptureIntent` asked for this, perhaps before any
    /// screen existed. `RootView` takes it and hands it to the Capture screen.
    public var requested: CaptureAction?

    public let environment: CaptureEnvironment
    public let recorder: VoiceRecorder
    @ObservationIgnored private let watchInbox: WatchInbox?
    @ObservationIgnored private var uploads: BackgroundUploadSession!
    @ObservationIgnored private var delivery: CaptureDelivery!
    /// Other processes' sessions (the share extension's) the system woke this app for.
    @ObservationIgnored private var adopted: [String: (BackgroundUploadSession, CaptureDelivery)] = [:]
    @ObservationIgnored private var unauthorized = false
    @ObservationIgnored private var handingOver = false
    @ObservationIgnored private var handOverAgain = false
    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private var arrivals: (any NSObjectProtocol)?
    @ObservationIgnored private let activity = RecordingActivity()
    @ObservationIgnored private let tones = Tones()
    /// The hands-free recording in progress, and what has gone wrong with it so far.
    @ObservationIgnored private var handsFree: HandsFreeReport?
    /// A hands-free recording a previous process did not finish, reported once recovered.
    @ObservationIgnored private var orphan: HandsFreeReport?
    @ObservationIgnored private var starting = false
    /// When this process's one `CaptureCenter` was made: at launch.
    @ObservationIgnored private let launchedAt = Date()

    public init(environment: CaptureEnvironment, watchInbox: WatchInbox? = nil) {
        self.environment = environment
        self.watchInbox = watchInbox
        recorder = VoiceRecorder(store: environment.recordings)
        recorder.stopsAfterSilence = true
        enrolledDevice = (try? environment.credentials.load())?.device
        (uploads, delivery) = environment.delivery(.app, afterDelivery: { await watchInbox?.reportDeliveries() },
                                                   onChange: { [weak self] in await self?.delivered($0) })
        recorder.onEnd = { [weak self] manifest in self?.recordingEnded(manifest) }
        activity.onLost = { [weak self] state in
            self?.fault(HandsFreeReport.Fault(step: "The Live Activity ended while recording (state \(state)); recording continued"))
        }
        orphan = Self.takeMarker()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in self?.send() }
        }
        monitor.start(queue: .global(qos: .utility))
        arrivals = NotificationCenter.default.addObserver(forName: .watchRecordingArrived, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handOverRecordings() }
        }
        // A Live Activity left by a process that died while recording: that
        // recording is recovered below, as interrupted.
        activity.endAll()
        // Recovery at launch, on screen or in the background: anything a crash,
        // a kill or a reboot left behind is reconciled, encoded and sent, and
        // the upload session is reconciled with the tasks the system still holds.
        handOverRecordings()
    }

    public var contexts: [CaptureContext] { environment.configuration.contexts }

    // MARK: - Recording

    /// Starts recording from the app's button. Throws with a message for the
    /// owner when the microphone or storage refuses; nothing shows as
    /// recording then.
    public func startRecording() async throws {
        _ = try await start(handsFree: false)
    }

    /// Starts recording for the recording intent (Siri, Shortcuts, the Action
    /// button, the controls), on screen or not. Every failure to start throws
    /// a one-sentence `CaptureIntentError` for Siri to speak and queues one
    /// diagnostic note. Returns false if a recording was already running.
    public func startHandsFree() async throws -> Bool {
        do {
            return try await start(handsFree: true)
        } catch let error as CaptureIntentError {
            throw error
        } catch {
            throw CaptureIntentError(Self.sentence(for: error))
        }
    }

    /// The Live Activity is requested first, then the microphone: Apple
    /// requires an audio-recording intent to start a Live Activity when it
    /// begins recording, and the request is made while the intent's
    /// permission to start one from the background is fresh. If it cannot
    /// start, recording goes on (no words are lost) and a hands-free
    /// recording reports it. The start tone plays once audio is on disk.
    private func start(handsFree: Bool) async throws -> Bool {
        guard !recorder.isRecording, !starting else { return false }
        starting = true
        defer { starting = false }
        let identity = environment.newRecording(context: context)
        // The recording intent runs with the app not in front, where iOS
        // refuses a session that would silence other audio; that start mixes.
        let mixing = handsFree && !Self.isInFront
        var report = handsFree ? newReport() : nil
        report?.recording = identity.sequenceKey
        report?.session = mixing ? "mixes with other audio" : "exclusive"
        do {
            try activity.start(startedAt: Date())
        } catch {
            report?.faults.append(.init(step: "Starting the Live Activity (recording went on without it)", error: error))
        }
        do {
            try await recorder.start(identity, mixing: mixing)
        } catch {
            activity.end()
            if var report {
                report.faults.append(.init(step: "Starting the recorder", error: recorder.startError ?? error))
                report.setupFallback = recorder.setupFallback
                report.recording = nil
                send(report)
                playTone(.failed)
            }
            throw error
        }
        notice = nil
        if let startedAt = recorder.startedAt { activity.update(startedAt: startedAt) }
        if var report {
            report.microphone = recorder.input.map(Self.describe)
            report.setupFallback = recorder.setupFallback
            self.handsFree = report
            Self.saveMarker(report)
        }
        // The start tone waits for the first audio on disk, as the button's red does.
        Task { [weak self] in
            for _ in 0..<100 {
                guard let self, self.recorder.current?.id == identity.id else { return }
                if self.recorder.savedDuration > 0 { self.playTone(.started); return }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        // The place is looked up only after the recording is committed, and it
        // never delays saving or delivery: if it arrives after the recording
        // was handed to the queue, it is dropped.
        let store = environment.recordings
        Task {
            if let location = await LocationProvider.current(timeout: .seconds(10)) {
                await store.setLocation(location, for: identity.id)
            }
        }
        return true
    }

    /// Stop means saved on this device; delivery starts after (see `init`).
    public func stopRecording() async {
        if await recorder.stop() == nil {
            activity.end()
            notice = "Nothing was recorded."
        }
    }

    private func recordingEnded(_ manifest: RecordingManifest) {
        activity.end()
        let interrupted = manifest.state != .saved
        notice = interrupted ? "Recording interrupted. What was recorded is saved on this device."
            : recorder.stoppedForSilence ? "Saved on this device after a minute of silence" : "Saved on this device"
        if var report = handsFree {
            handsFree = nil
            Self.clearMarker()
            if interrupted {
                report.faults.append(.init(step: "Recording ended interrupted", message: manifest.interruption))
            }
            if !report.faults.isEmpty {
                report.savedSeconds = manifest.duration
                report.interruption = manifest.interruption
                report.endDetail = recorder.endDetail
                send(report)
            }
        }
        playTone(interrupted ? .failed : .saved)
        handOverRecordings()
    }

    /// A fault in the running hands-free recording: kept, and reported once
    /// when it ends (or at the next launch, if the process does not survive).
    private func fault(_ fault: HandsFreeReport.Fault) {
        guard handsFree != nil else { return }
        handsFree?.faults.append(fault)
        if let report = handsFree { Self.saveMarker(report) }
    }

    // MARK: - Hands-free diagnostics

    private func newReport() -> HandsFreeReport {
        let now = Date()
        var report = HandsFreeReport(startedAt: now, os: ProcessInfo.processInfo.operatingSystemVersionString,
                                     app: environment.configuration.clientLabel, atStart: Self.conditions())
        report.processAge = now.timeIntervalSince(launchedAt)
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
        guard var report = orphan else { return }
        orphan = nil
        report.faults.append(.init(step: "The app's process ended while recording (iOS ended it or it crashed); recovered at the next launch"))
        if let key = report.recording {
            if let item = await environment.queue.record(sequenceKey: key) {
                report.savedSeconds = item.recording?.duration
                report.interruption = item.recording?.interruption
            } else if let manifest = await environment.recordings.list().first(where: { $0.identity.sequenceKey == key }) {
                report.savedSeconds = manifest.duration
                report.interruption = manifest.interruption
            }
        }
        send(report)
    }

    private static let markerKey = "HandsFreeRecordingInProgress"

    private static func saveMarker(_ report: HandsFreeReport) {
        UserDefaults.standard.set(try? JSONEncoder().encode(report), forKey: markerKey)
    }

    private static func clearMarker() { UserDefaults.standard.removeObject(forKey: markerKey) }

    /// Reads and removes the marker, so it is reported at most once.
    private static func takeMarker() -> HandsFreeReport? {
        defer { clearMarker() }
        return UserDefaults.standard.data(forKey: markerKey).flatMap { try? JSONDecoder().decode(HandsFreeReport.self, from: $0) }
    }

    private static func conditions() -> HandsFreeReport.Conditions {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance(), route = session.currentRoute
        func ports(_ list: [AVAudioSessionPortDescription]) -> [String] { list.map { "\($0.portType.rawValue) \"\($0.portName)\"" } }
        let app = switch UIApplication.shared.applicationState {
        case .active: "active"
        case .inactive: "inactive"
        case .background: "background"
        @unknown default: "unknown"
        }
        return .init(inputs: ports(route.inputs), outputs: ports(route.outputs),
                     protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable,
                     liveActivitiesEnabled: RecordingActivity.areEnabled,
                     app: app, otherAudio: session.isOtherAudioPlaying)
        #else
        return .init(inputs: [], outputs: [], protectedDataAvailable: true, liveActivitiesEnabled: false)
        #endif
    }

    private static func describe(_ input: AudioInput) -> String {
        "\(input.portType ?? "?") \"\(input.name ?? "?")\", \(Int(input.sampleRate)) Hz, \(input.channels) channel\(input.channels == 1 ? "" : "s")"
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
        tones.play(tone, recording: recorder.isRecording) { [weak self] in
            guard let self else { return true }
            return !self.recorder.isRecording && !self.starting
        }
    }

    /// Encodes and hands finished recordings to the queue, adopts what arrived
    /// from the Watch, then sends. Run at launch (including a background
    /// launch), after a recording ends, on each background wake for uploads,
    /// and when the app comes forward: an encode cut short by suspension or a
    /// kill starts again from the saved audio.
    public func handOverRecordings(now: Bool = false) {
        if handingOver { handOverAgain = true; return }
        handingOver = true
        Task {
            let work = BackgroundWork("Prepare recording to send")
            repeat {
                handOverAgain = false
                await environment.reconcileRecordings()
                await watchInbox?.process()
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
        handOverRecordings()
        if identifier == uploads.identifier {
            uploads.whenEventsFinish(done)
            return
        }
        guard let uploader = environment.uploader(forSession: identifier) else { done(); return }
        if adopted[identifier] == nil {
            let opened = environment.delivery(uploader, afterDelivery: { [watchInbox] in await watchInbox?.reportDeliveries() },
                                              onChange: { [weak self] in await self?.delivered($0) })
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
        let local = recordings.map { manifest in
            RecordingRow(source: .recording(manifest.id), capturedAt: manifest.identity.capturedAt,
                         duration: manifest.duration, interruption: manifest.interruption, microphone: manifest.input?.label,
                         state: manifest.problem.map { .problem($0) } ?? .saved,
                         audio: environment.recordings.playableURL(manifest))
        }
        let queued = (pending + rejected + delivered).filter { $0.kind == .audio }.map { item in
            let state: RecordingRow.State = switch item.state {
            case .pending: .waiting(item.lastError)
            case .rejected(let reason, let message): .refused(message ?? reason)
            case .delivered: .sent
            }
            return RecordingRow(source: .queued(item.id), capturedAt: item.capturedAt, duration: item.recording?.duration,
                                interruption: item.recording?.interruption, microphone: item.recording?.microphone, state: state,
                                audio: environment.queue.payloadURL(item))
        }
        return (local + queued).sorted { $0.capturedAt > $1.capturedAt }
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
        send(now: true)
    }

    /// Removes the credential from this device. Revoking it at the edge is the owner's separate step.
    public func unenroll() throws {
        try environment.credentials.remove()
        enrolledDevice = nil
        status = .needsEnrollment
    }
}

/// The intents and the Home Screen quick actions reach the app through this.
extension CaptureCenter: CaptureControlling {
    public func open(_ action: CaptureAction) { requested = action }
}

extension Notification.Name {
    /// Posted when a recording from the Watch was staged on this phone.
    public static let watchRecordingArrived = Notification.Name("HumanwareWatchRecordingArrived")
}

/// One recording in the Capture screen's list.
public struct RecordingRow: Identifiable, Equatable {
    public enum Source: Equatable, Hashable {
        case recording(UUID)
        case queued(UUID)
    }

    public enum State: Equatable {
        /// Saved on this device, being prepared for the queue.
        case saved
        /// Could not be prepared or handed over yet; retried.
        case problem(String)
        case waiting(String?)
        case refused(String)
        case sent
    }

    public let source: Source
    public let capturedAt: String
    public let duration: TimeInterval?
    public let interruption: String?
    /// The microphone's name, such as "AirPods Pro", when known.
    public let microphone: String?
    public let state: State
    public let audio: URL?

    public var id: Source { source }
    /// Not yet confirmed by the service: deleting it would lose it.
    public var isUndelivered: Bool { state != .sent }
    public var canRetry: Bool {
        switch state {
        case .problem, .waiting, .refused: true
        case .saved, .sent: false
        }
    }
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
