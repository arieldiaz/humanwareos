import AVFoundation
import Foundation
import HumanwareKit
import Observation
import WatchKit

/// The Watch's capture: it records into its own container with no phone, no
/// network and no location, then sends each recording itself, through its
/// own capture queue and background upload session (`WatchDelivery`), with
/// the credential its iPhone gave it.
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
        if let delivery {
            // Created at launch, before anything else, so the system reports uploads that finished while the app was not running.
            uploads.activate { await delivery.handle($0) }
        } else {
            notice = "This build has no capture address, so recordings stay on this Watch."
        }
        recorder.onEnd = { [weak self] _ in self?.handOver() }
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

    /// Start or Stop. The identity (this Watch, this build, now) is fixed here.
    func toggle() async {
        if recorder.isRecording {
            await recorder.stop()
            return
        }
        guard !starting else { return }
        starting = true
        defer { starting = false }
        do {
            try await recorder.start(CaptureIdentity(capturedAt: Date(), device: device, client: client, context: nil))
            problem = nil
            await refresh()
        } catch {
            problem = (error as? LocalizedError)?.errorDescription ?? "Recording could not start."
        }
    }

    /// The complication was tapped or the intent ran. The microphone starts
    /// only with the app on screen, so a request that arrives before then waits for it.
    func recordRequested() {
        guard !recorder.isRecording else { return }
        recordPending = true
        startRequestedRecording()
    }

    /// Starts a requested recording if the app is on screen.
    func startRequestedRecording() {
        guard recordPending, WKApplication.shared().applicationState == .active else { return }
        recordPending = false
        guard !recorder.isRecording else { return }
        Task { await toggle() }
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
