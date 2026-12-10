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

    public init(environment: CaptureEnvironment, watchInbox: WatchInbox? = nil) {
        self.environment = environment
        self.watchInbox = watchInbox
        recorder = VoiceRecorder(store: environment.recordings)
        enrolledDevice = (try? environment.credentials.load())?.device
        (uploads, delivery) = environment.delivery(.app, afterDelivery: { await watchInbox?.reportDeliveries() },
                                                   onChange: { [weak self] in await self?.delivered($0) })
        recorder.onEnd = { [weak self] manifest in
            self?.activity.end()
            self?.notice = manifest.state == .saved ? "Saved on this device" : "Recording interrupted. What was recorded is saved on this device."
            self?.handOverRecordings()
        }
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

    /// Starts recording into the store and shows the Live Activity with the
    /// elapsed time and Stop. Throws with a message for the owner when the
    /// microphone or storage refuses; nothing shows as recording then. The
    /// app's button and the recording intent (Action button, Lock Screen,
    /// Control Center, Siri) both come here, on screen or not.
    public func startRecording() async throws {
        guard !recorder.isRecording else { return }
        let identity = environment.newRecording(context: context)
        try await recorder.start(identity)
        notice = nil
        if let startedAt = recorder.startedAt { activity.start(startedAt: startedAt) }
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

    /// Stop means saved on this device; delivery starts after (see `init`).
    public func stopRecording() async {
        if await recorder.stop() == nil {
            activity.end()
            notice = "Nothing was recorded."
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
                         duration: manifest.duration, interruption: manifest.interruption,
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
                                interruption: item.recording?.interruption, state: state,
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
