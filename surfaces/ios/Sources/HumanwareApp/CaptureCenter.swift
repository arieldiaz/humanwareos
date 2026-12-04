import Foundation
import HumanwareKit
import HumanwareShared
import Network
import Observation
#if os(iOS)
import UIKit
#endif

/// The app's view of capture: the recorder, recordings still on this side of
/// the queue, what is waiting, refused or sent, and whether this device can
/// send at all. Every capture is saved on the device first and delivered from
/// there, so the screen never waits on the network. Recordings from the Watch
/// arrive through `watchInbox` and join the same queue.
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

    public let environment: CaptureEnvironment
    public let recorder: VoiceRecorder
    private let watchInbox: WatchInbox?
    private var runner: Task<Void, Never>?
    private var generation = 0
    /// Set when `send` is called during a pass, so a capture queued just as the pass ends is not left waiting.
    private var askedAgain = false
    private var handingOver = false
    private var handOverAgain = false
    private let monitor = NWPathMonitor()
    private var arrivals: (any NSObjectProtocol)?

    public init(environment: CaptureEnvironment, watchInbox: WatchInbox? = nil) {
        self.environment = environment
        self.watchInbox = watchInbox
        recorder = VoiceRecorder(store: environment.recordings)
        enrolledDevice = (try? environment.credentials.load())?.device
        recorder.onEnd = { [weak self] manifest in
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
        // Recovery at launch: anything a crash, a kill or a reboot left behind is reconciled and sent.
        handOverRecordings()
    }

    public var contexts: [CaptureContext] { environment.configuration.contexts }

    // MARK: - Recording

    /// Starts recording into the store. Throws with a message for the owner
    /// when the microphone or storage refuses; nothing shows as recording then.
    public func startRecording() async throws {
        let identity = environment.newRecording(context: context)
        try await recorder.start(identity)
        notice = nil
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
        if await recorder.stop() == nil { notice = "Nothing was recorded." }
    }

    /// Encodes and hands finished recordings to the queue, adopts what arrived
    /// from the Watch, then sends.
    public func handOverRecordings() {
        if handingOver { handOverAgain = true; return }
        handingOver = true
        Task {
            let work = BackgroundWork("Prepare recording to send")
            repeat {
                handOverAgain = false
                await environment.reconcileRecordings()
                await watchInbox?.process()
            } while handOverAgain
            work.end()
            handingOver = false
            await refresh()
            send()
        }
    }

    // MARK: - Captures

    /// Queues a capture durably, then starts delivery. Returns false when it could not be saved.
    @discardableResult
    public func capture(_ content: CaptureDraft.Content, note: String? = nil) async -> Bool {
        do {
            try await environment.queue.enqueue(CaptureDraft(content, note: note, context: context))
            notice = nil
        } catch {
            notice = "Not saved: \(error.localizedDescription)"
            return false
        }
        await refresh()
        send()
        return true
    }

    /// Delivers until the queue is empty, backing off while offline. Safe to
    /// call often: a call while a retry is waiting (the network came back, the
    /// app came forward) retries at once.
    public func send() {
        if runner != nil {
            guard status == .waiting else { askedAgain = true; return }
            runner?.cancel()
        }
        generation += 1
        let mine = generation
        runner = Task { [weak self] in await self?.deliver(generation: mine) }
    }

    private func deliver(generation mine: Int) async {
        let policy = RetryPolicy()
        var attempt = 0, sent = 0
        while !Task.isCancelled, mine == generation {
            status = .sending
            askedAgain = false
            let result = await environment.queue.drain()
            await watchInbox?.reportDeliveries()
            await refresh()
            guard mine == generation else { return }
            sent += result.delivered
            switch result.stopped {
            case .transient:
                status = .waiting
                attempt += 1
                try? await Task.sleep(for: .seconds(policy.delay(attempt: attempt, random: .random(in: 0..<1))))
                continue
            case .unauthorized: status = .needsEnrollment
            case .busy: status = pending.isEmpty ? .idle : .waiting
            case .empty: status = .idle
            }
            if askedAgain { continue }
            if sent > 0 { notice = sent == 1 ? "Sent" : "Sent \(sent)" }
            runner = nil
            return
        }
    }

    public func refresh() async {
        let active = recorder.current?.id
        recordings = await environment.recordings.list().filter { $0.id != active }
        pending = (try? await environment.queue.pending()) ?? []
        rejected = (try? await environment.queue.rejected()) ?? []
        delivered = (try? await environment.queue.delivered()) ?? []
    }

    /// Retry from the list: a refused item goes back in line; anything waiting is tried now.
    public func retry(_ row: RecordingRow) async {
        switch row.source {
        case .recording: handOverRecordings()
        case .queued(let id):
            if rejected.contains(where: { $0.id == id }) { try? await environment.queue.retry(id) }
            await refresh()
            send()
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
        send()
    }

    /// Removes the credential from this device. Revoking it at the edge is the owner's separate step.
    public func unenroll() throws {
        try environment.credentials.remove()
        enrolledDevice = nil
        status = .needsEnrollment
    }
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
