import AVFoundation
import Foundation
import HumanwareKit
import Observation
import WatchKit

/// The Watch's capture: it records into its own container with no phone, no
/// network and no location, then sends each recording itself, through its
/// own capture queue and background upload session (`WatchDelivery`), with
/// the credential its iPhone gave it. It records from connected AirPods when
/// watchOS routes them, stops after a minute without speech, plays the
/// iPhone's tones into headphones, and a recording started hands-free (Siri,
/// the Action button, the complication) that goes wrong sends the iPhone's
/// diagnostic note.
@MainActor @Observable
final class WatchCaptureCenter {
    /// One per app process: the app's screen, the record intent and the
    /// background tasks all reach the same recorder and delivery.
    static let shared = WatchCaptureCenter()

    /// Newest first: recordings still in the store, then everything in the queue.
    private(set) var rows: [RecordingRow] = []
    /// Why nothing is being sent and what to do, for the owner.
    private(set) var notice: String?
    /// Why recording could not start, for the owner.
    var problem: String?
    let recorder: VoiceRecorder

    @ObservationIgnored private let recordings: RecordingStore
    /// Nil only in a build with no capture host, which also leaves the iPhone app unconfigured.
    @ObservationIgnored private let delivery: WatchDelivery?
    @ObservationIgnored private let uploads: BackgroundUploadSession
    @ObservationIgnored private let link = WatchSessionLink()
    @ObservationIgnored private let device: CaptureDevice
    @ObservationIgnored private let client: String
    @ObservationIgnored private var handingOver = false
    @ObservationIgnored private var handOverAgain = false
    @ObservationIgnored private var handOverNow = false
    @ObservationIgnored private var starting = false
    /// A recording asked for by the complication or the intent, started once the app is on screen.
    @ObservationIgnored private var recordPending = false
    /// Credential updates from the phone applied so far, compared with those the link received.
    @ObservationIgnored private var applied = 0
    @ObservationIgnored private let tones = Tones()
    /// The hands-free recording in progress, and what has gone wrong with it so far.
    @ObservationIgnored private var handsFree: HandsFreeReport?
    /// A hands-free recording a previous process did not finish, reported once recovered.
    @ObservationIgnored private var orphan: HandsFreeReport?
    /// When this process's one center was made: at launch.
    @ObservationIgnored private let launchedAt = Date()

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Humanware", isDirectory: true)
        let recordings = RecordingStore(directory: base.appendingPathComponent("recordings", isDirectory: true))
        let watch = WKInterfaceDevice.current()
        let device = CaptureDevice(name: watch.name, model: watch.model)
        let info = Bundle.main.infoDictionary ?? [:]
        let client = "watchos/\(info["CFBundleShortVersionString"] as? String ?? "0") (\(info["CFBundleVersion"] as? String ?? "0"))"
        let uploads = BackgroundUploadSession(identifier: (Bundle.main.bundleIdentifier ?? "humanware.watch") + ".uploads",
                                              sharedContainer: nil)
        let refresh: @Sendable () async -> Void = { await WatchCaptureCenter.shared.refresh() }
        let delivery = Self.captureEndpoint(info).map { endpoint in
            WatchDelivery(directory: base, recordings: recordings, endpoint: endpoint,
                          credentials: KeychainCredentialStore(), session: uploads, device: device, client: client,
                          onChange: refresh)
        }
        self.recordings = recordings
        self.device = device
        self.client = client
        self.uploads = uploads
        self.delivery = delivery
        recorder = VoiceRecorder(store: recordings)
        recorder.stopsAfterSilence = true
        orphan = HandsFreeReport.takeKept()
        if let delivery {
            // Created at launch, before anything else, so the system reports uploads that finished while the app was not running.
            uploads.activate { await delivery.handle($0) }
        } else {
            notice = "This build has no capture address, so recordings stay on this Watch."
        }
        recorder.onEnd = { [weak self] manifest in self?.recordingEnded(manifest) }
        let updates = link.updates
        Task { [weak self, delivery] in
            for await update in updates {
                try? await delivery?.receive(update)
                await self?.refresh()
                self?.applied += 1
            }
        }
        link.activate()
    }

    /// `https://<CaptureHost>/capture`, from the same build setting as the iPhone's.
    private static func captureEndpoint(_ info: [String: Any]) -> URL? {
        guard let host = (info["Humanware"] as? [String: Any])?["CaptureHost"] as? String,
              !host.isEmpty, !host.contains("$("), !host.contains("/") else { return nil }
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = host
        parts.path = "/capture"
        return parts.url
    }

    // MARK: Recording

    /// Start or Stop, from the app's button.
    func toggle() async {
        if recorder.isRecording {
            await recorder.stop()
            return
        }
        await start(handsFree: false)
    }

    /// The complication was tapped or the record intent ran (Siri, the Action
    /// button, Shortcuts). The microphone starts only with the app on screen,
    /// so a request that arrives before then waits for it: the scene coming
    /// forward starts it, and so does watchOS reporting the app active within
    /// five seconds, whichever is first.
    func recordRequested() {
        guard !recorder.isRecording else { return }
        recordPending = true
        Task {
            for _ in 0..<50 where recordPending {
                if WKApplication.shared().applicationState == .active { startRequestedRecording(); return }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// The app is on screen: starts the requested recording, if one waits.
    func startRequestedRecording() {
        guard recordPending else { return }
        recordPending = false
        Task { await start(handsFree: true) }
    }

    /// The stop intent ran: stops and saves, and drops a start still waiting for the screen.
    func stopRequested() async {
        recordPending = false
        await recorder.stop()
    }

    /// The identity (this Watch, this build, now) is fixed here. A hands-free
    /// start keeps a report: one that fails, records from the Watch although a
    /// headset was there, or ends interrupted sends it as a diagnostic note.
    private func start(handsFree: Bool) async {
        guard !recorder.isRecording, !starting else { return }
        starting = true
        defer { starting = false }
        let identity = CaptureIdentity(capturedAt: Date(), device: device, client: client, context: nil)
        var report = handsFree ? newReport() : nil
        report?.recording = identity.sequenceKey
        do {
            try await recorder.start(identity)
        } catch {
            problem = (error as? LocalizedError)?.errorDescription ?? "Recording could not start."
            if var report {
                report.failedToStart(recorder.startError ?? error, setupFallback: recorder.setupFallback)
                send(report)
                playTone(.failed)
            }
            return
        }
        problem = nil
        if var report {
            report.started(input: recorder.input, setupFallback: recorder.setupFallback, route: Self.conditions())
            self.handsFree = report
            HandsFreeReport.keep(report)
        }
        tones.playStarted(recorder, id: identity.id, canRelease: canReleaseTones)
        await refresh()
    }

    private func recordingEnded(_ manifest: RecordingManifest) {
        if let report = handsFree {
            handsFree = nil
            HandsFreeReport.keep(nil)
            if let report = report.ended(manifest, endDetail: recorder.endDetail) { send(report) }
        }
        playTone(manifest.state == .saved ? .saved : .failed)
        handOver()
    }

    // MARK: Hands-free diagnostics

    private func newReport() -> HandsFreeReport {
        let now = Date()
        var report = HandsFreeReport(startedAt: now, platform: "watchOS", os: ProcessInfo.processInfo.operatingSystemVersionString,
                                     app: client, atStart: Self.conditions())
        report.processAge = now.timeIntervalSince(launchedAt)
        return report
    }

    private static func conditions() -> HandsFreeReport.Conditions {
        let app = switch WKApplication.shared().applicationState {
        case .active: "active"
        case .inactive: "inactive"
        case .background: "background"
        @unknown default: "unknown"
        }
        return .now(app: app)
    }

    /// Queues the report as one text note marked `diagnostic`, like any
    /// capture, and sends it. Where it cannot be queued, the Watch says so.
    private func send(_ report: HandsFreeReport) {
        let text = report.text(now: Self.conditions())
        let step = report.faults.last?.step ?? "unknown step"
        guard let delivery else {
            say("A hands-free recording failed (\(step)), and this build cannot send its diagnostic.")
            return
        }
        Task {
            do {
                _ = try await delivery.queue.enqueue(CaptureDraft(.note(text), context: "diagnostic"))
                handOver()
            } catch {
                say("A hands-free recording failed (\(step)), and its diagnostic could not be saved: \(error.localizedDescription)")
            }
        }
    }

    /// The previous process ended during a hands-free recording: report it
    /// once, with what was recovered. Runs after recovery.
    private func reportOrphan() async {
        guard let report = orphan else { return }
        orphan = nil
        send(await report.orphaned(queue: delivery?.queue, recordings: recordings))
    }

    /// A line on the Watch, added to whatever it already says.
    private func say(_ line: String) {
        problem = [problem, line].compactMap { $0 }.joined(separator: "\n")
    }

    private func playTone(_ tone: CueTone) {
        tones.play(tone, recording: recorder.isRecording, canRelease: canReleaseTones)
    }

    /// The tones' playback session may close only while nothing records or starts.
    private var canReleaseTones: @MainActor () -> Bool {
        { [weak self] in
            guard let self else { return true }
            return !self.recorder.isRecording && !self.starting
        }
    }

    // MARK: Delivery

    /// Recovers and encodes finished recordings, queues them, and hands them
    /// to the background upload session. Run at launch, after a recording
    /// ends, on a background wake, and coming forward (`now`: the owner is
    /// here). After Stop the audio session is already off, so this asks
    /// watchOS for time to finish; if the time runs out, the next launch
    /// encodes again from the saved audio.
    func handOver(now: Bool = false) {
        handOverNow = handOverNow || now
        if handingOver { handOverAgain = true; return }
        handingOver = true
        let activity = ExpiringActivity("Prepare recording to send")
        Task {
            repeat {
                handOverAgain = false
                let now = handOverNow
                handOverNow = false
                await delivery?.handOver(now: now)
            } while handOverAgain
            handingOver = false
            await reportOrphan()
            await refresh()
            activity.end()
        }
    }

    /// For a WatchConnectivity background wake: returns once the session is
    /// activated, holds nothing more for this app, and every update it
    /// delivered has been applied, or after 20 seconds.
    func settle() async {
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, !Task.isCancelled, !(link.isSettled && applied >= link.received) {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// For a background URL session wake: the session, created at launch, is
    /// already delivering its events; this returns once every one delivered
    /// so far is recorded, or after 20 seconds, or when watchOS ends the task.
    func finishBackgroundEvents(_ identifier: String) async {
        guard identifier == uploads.identifier, delivery != nil else { return }
        handOver()
        let once = Once()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                once.set(continuation)
                uploads.whenEventsFinish { once.resume() }
                Task { try? await Task.sleep(for: .seconds(20)); once.resume() }
            }
        } onCancel: {
            once.resume()
        }
    }

    func refresh() async {
        guard let delivery else {
            let active = recorder.current?.id
            rows = RecordingRow.list(recordings: await recordings.list().filter { $0.id != active },
                                     playable: recordings.playableURL, queued: [], payload: { _ in nil })
            return
        }
        let status = await delivery.status(excluding: recorder.current?.id)
        rows = status.rows
        notice = status.notice
    }
}

/// Resumes a continuation once, whichever comes first.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var done = false

    func set(_ continuation: CheckedContinuation<Void, Never>) {
        let resumeNow = lock.withLock {
            if done { return true }
            self.continuation = continuation
            return false
        }
        if resumeNow { continuation.resume() }
    }

    func resume() {
        let pending = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            done = true
            defer { continuation = nil }
            return continuation
        }
        pending?.resume()
    }
}

/// Time from watchOS to finish work after the app leaves the screen
/// (`ProcessInfo.performExpiringActivity`, the watchOS counterpart of a
/// background task). The block holds the assertion until `end`, or until the
/// system says time is up.
final class ExpiringActivity: Sendable {
    private let finished = DispatchSemaphore(value: 0)

    init(_ reason: String) {
        let finished = finished
        ProcessInfo.processInfo.performExpiringActivity(withReason: reason) { expired in
            if expired { finished.signal() } else { finished.wait() }
        }
    }

    func end() { finished.signal() }
}

/// Plays a recording through the Watch's speaker or connected headphones.
@MainActor @Observable
final class WatchPlayer {
    private(set) var playing: URL?
    @ObservationIgnored private var player: AVAudioPlayer?

    func toggle(_ url: URL) {
        let same = playing == url
        stop()
        guard !same else { return }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
            // A queued recording's file is named `.payload`; say what it holds.
            let hint = url.pathExtension == "payload" ? AVFileType.m4a.rawValue : nil
            let player = try AVAudioPlayer(contentsOf: url, fileTypeHint: hint)
            player.play()
            self.player = player
            playing = url
        } catch {
            stop()
        }
    }

    func stop() {
        player?.stop()
        player = nil
        playing = nil
    }

    /// Clears the state once playback has ended by itself.
    func update() {
        if let player, !player.isPlaying { stop() }
    }
}
