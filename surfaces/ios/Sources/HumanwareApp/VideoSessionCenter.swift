import Foundation
import HumanwareKit
import Network
import Observation

/// Video sessions on this iPhone: where they are kept, what each one shows,
/// and their delivery to the mini over the paired private route. One exists
/// per app process, made at launch whether or not any screen opens, because
/// iOS may launch the app in the background to report a finished upload.
///
/// The sessions live in the app's own Application Support folder (not the App
/// Group, never the Photos library), excluded from backup. Delivery has its own
/// background upload session, Wi-Fi only, apart from the capture queue's.
@MainActor @Observable
public final class VideoSessionCenter {
    private static let motionKey = "humanware.video.smoothMotion"

    /// Newest first, as Settings lists them.
    public private(set) var rows: [VideoSessionRow] = []
    public private(set) var paired = false
    /// Why nothing can be sent right now, when that is the whole story.
    public private(set) var problem: String?
    public private(set) var onWiFi = true
    /// 60 a second, the default; false is 30, for an iPhone that runs hot.
    public private(set) var smoothMotion: Bool
    /// A video session is being recorded on this screen. Voice recording waits.
    public var isRecording = false

    public var fps: Int { smoothMotion ? VideoRules.defaultFps : VideoRules.reducedFps }

    public let uploadIdentifier: String
    let store: VideoSessionStore
    let delivery: VideoDelivery
    private let uploads: BackgroundUploadSession
    private let pairing: any PairingStore
    let clientLabel: String
    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private var started = false

    /// - Parameters:
    ///   - directory: the folder the sessions live in.
    ///   - pairing: where this device's pairing is kept; only `load()` is used.
    public init(directory: URL, identifier: String, clientLabel: String, pairing: any PairingStore) {
        uploadIdentifier = identifier
        self.clientLabel = clientLabel
        self.pairing = pairing
        smoothMotion = UserDefaults.standard.object(forKey: Self.motionKey) as? Bool ?? true
        let store = VideoSessionStore(directory: directory)
        self.store = store
        let uploads = BackgroundUploadSession(identifier: identifier, sharedContainer: nil, allowsCellularAccess: false)
        self.uploads = uploads
        // Delivery reports to this center, which does not exist as an object until every property is set.
        let relay = Relay()
        let delivery = VideoDelivery(store: store, pairing: pairing, session: uploads, onChange: { _ in await relay.refresh() })
        self.delivery = delivery
        uploads.activate { await delivery.handle($0) }
        monitor.pathUpdateHandler = { [weak self] path in
            let wifi = path.status == .satisfied && path.usesInterfaceType(.wifi)
            Task { @MainActor in
                self?.onWiFi = wifi
                if path.status == .satisfied { self?.send() }
            }
        }
        monitor.start(queue: .global(qos: .utility))
        relay.center = self
    }

    private final class Relay: @unchecked Sendable {
        private let lock = NSLock()
        private weak var target: VideoSessionCenter?
        var center: VideoSessionCenter? {
            get { lock.withLock { target } }
            set { lock.withLock { target = newValue } }
        }
        func refresh() async { await center?.refresh() }
    }

    /// The default place: `…/Application Support/VideoSessions`.
    public static func defaultDirectory() -> URL {
        let support = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("VideoSessions", isDirectory: true)
    }

    /// Finishes any session a dead process left recording, reconciles delivery
    /// with the tasks the system still holds, and sends. Call once, at launch.
    public func launch() {
        guard !started else { return }
        started = true
        Task {
            let work = BackgroundWork("Prepare video session")
            await store.recoverInterrupted()
            await refresh()
            await delivery.start()
            work.end()
        }
    }

    /// The system woke the app for this session's events; `done` is its handler.
    public func handleBackgroundEvents(done: @escaping @Sendable () -> Void) {
        launch()
        uploads.whenEventsFinish(done)
    }

    public func refresh() async {
        let records = store.sessions()
        do { paired = try pairing.load() != nil } catch { paired = false }
        let shares = await delivery.progress()
        rows = VideoSessionRow.list(records, paired: paired, paused: store.isPaused, progress: shares, onWiFi: onWiFi)
    }

    public func record(_ id: String) -> VideoSessionRecord? { store.record(id) }

    /// Sends what waits. `now` is for the owner being here: a retry in its backoff goes at once.
    public func send(now: Bool = false) {
        Task {
            let result = await delivery.send(now: now)
            problem = result.problem
        }
    }

    public func setSmoothMotion(_ on: Bool) {
        smoothMotion = on
        UserDefaults.standard.set(on, forKey: Self.motionKey)
    }

    // MARK: - A session's life

    func begin(settings: VideoSettings) throws -> VideoSessionRecord {
        try store.begin(settings: settings, client: clientLabel, location: nil)
    }

    /// Stop: ends the session and starts its delivery. The manifest waits
    /// while the Saved screen shows, so the note typed there is not left behind.
    func finish(_ id: String) async -> VideoSessionRecord? {
        await delivery.holdManifest(id)
        let record = try? store.finish(id)
        guard let record else {
            await delivery.releaseManifest(id)
            await refresh()
            return nil
        }
        send(now: true)
        await refresh()
        return record
    }

    /// The Saved screen or an editor is showing for this session.
    func hold(_ id: String) { Task { await delivery.holdManifest(id) } }

    /// Done, or the app left: the manifest may go.
    func release(_ id: String) { Task { await delivery.releaseManifest(id); await refresh() } }

    func setLabel(_ id: String, _ label: String?) async {
        try? store.setLabel(id, label)
        await delivery.edited(id)
        await refresh()
    }

    func setNote(_ id: String, _ note: String) async {
        try? store.setNote(id, note)
        await delivery.edited(id)
        await refresh()
    }

    public func retry(_ id: String) {
        Task { await delivery.retry(id); await refresh() }
    }

    /// Deletes a session from this iPhone. The screen asks first for one the mini has not confirmed.
    public func delete(_ id: String) {
        Task { try? await delivery.discard(id); await refresh() }
    }
}
