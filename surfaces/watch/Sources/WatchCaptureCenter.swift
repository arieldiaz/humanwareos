import AVFAudio
import Foundation
import HumanwareKit
import Observation
import WatchKit

/// The Watch's capture: it records into its own container with no phone, no
/// network and no location, then hands each recording to the outbox, which
/// sends it to the phone and keeps the original until the phone confirms it.
@MainActor @Observable
final class WatchCaptureCenter {
    /// One per app process: the app's screen, the record intent and the
    /// WatchConnectivity background task all reach the same recorder and outbox.
    static let shared = WatchCaptureCenter()

    struct Row: Identifiable, Equatable {
        let id: String
        let capturedAt: Date?
        let duration: TimeInterval?
        let interruption: String?
        let status: WatchRecordingStatus
        /// Why it could not be prepared yet; it is retried.
        let problem: String?
        let audio: URL?
    }

    /// Newest first: recordings still in the store, then everything in the outbox.
    private(set) var rows: [Row] = []
    /// Why recording could not start, for the owner.
    var problem: String?
    let recorder: VoiceRecorder

    @ObservationIgnored private let recordings: RecordingStore
    @ObservationIgnored private let outbox: WatchOutbox
    @ObservationIgnored private let link = WatchSessionLink()
    @ObservationIgnored private let device: CaptureDevice
    @ObservationIgnored private let client: String
    @ObservationIgnored private var handingOver = false
    @ObservationIgnored private var handOverAgain = false
    @ObservationIgnored private var starting = false
    /// A recording asked for by the complication or the intent, started once the app is on screen.
    @ObservationIgnored private var recordPending = false
    /// Events from the phone applied so far, compared with those the link received.
    @ObservationIgnored private var applied = 0

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Humanware", isDirectory: true)
        recordings = RecordingStore(directory: base.appendingPathComponent("recordings", isDirectory: true))
        outbox = WatchOutbox(directory: base.appendingPathComponent("outbox", isDirectory: true), link: link)
        let watch = WKInterfaceDevice.current()
        device = CaptureDevice(name: watch.name, model: watch.model)
        let info = Bundle.main.infoDictionary ?? [:]
        client = "watchos/\(info["CFBundleShortVersionString"] as? String ?? "0") (\(info["CFBundleVersion"] as? String ?? "0"))"
        recorder = VoiceRecorder(store: recordings)
        recorder.onEnd = { [weak self] _ in self?.handOver() }
        let outbox = outbox, events = link.events
        Task { [weak self] in
            for await event in events {
                switch event {
                case .receipt(let receipt): await outbox.receive(receipt)
                case .connected: await outbox.send()
                }
                await self?.refresh()
                self?.applied += 1
            }
        }
        link.activate()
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

    /// For a WatchConnectivity background wake: returns once the session is
    /// activated, holds nothing more for this app, and every event it
    /// delivered has been applied, or after 20 seconds.
    func settle() async {
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, !(link.isSettled && applied >= link.received) {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    // MARK: Hand-over

    /// Recovers and encodes finished recordings, hands them to the outbox,
    /// sends what the phone has not acknowledged, and removes originals past
    /// their window. Run at launch, after a recording ends, and coming forward.
    func handOver() {
        if handingOver { handOverAgain = true; return }
        handingOver = true
        Task {
            repeat {
                handOverAgain = false
                await recordings.reconcile(into: outbox, device: device, client: client)
                await outbox.send()
                await outbox.removeExpired()
                await refresh()
            } while handOverAgain
            handingOver = false
        }
    }

    func refresh() async {
        let active = recorder.current?.id
        let local = await recordings.list().filter { $0.id != active }.map { manifest in
            Row(id: manifest.identity.sequenceKey, capturedAt: Self.date(manifest.identity.capturedAt), duration: manifest.duration,
                interruption: manifest.interruption, status: .savedOnWatch, problem: manifest.problem,
                audio: recordings.playableURL(manifest))
        }
        let sent = await outbox.list().map { item in
            Row(id: item.id, capturedAt: Self.date(item.transfer.identity.capturedAt), duration: item.transfer.recording.duration,
                interruption: item.transfer.recording.interruption, status: item.status, problem: nil,
                audio: outbox.mediaURL(item.id))
        }
        rows = (local + sent).sorted { $0.id > $1.id }
    }

    private static func date(_ iso: String) -> Date? {
        try? Date(iso, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }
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
            let player = try AVAudioPlayer(contentsOf: url)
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
