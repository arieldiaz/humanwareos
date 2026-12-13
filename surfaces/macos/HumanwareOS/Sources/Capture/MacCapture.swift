import Foundation
import HumanwareKit

/// What the owner is told about one capture. Each capture the panel sends
/// gets exactly one: the first answer that settles it, or after a while that
/// it is still on its way.
public enum CaptureNotice: Equatable, Sendable {
    case sent
    /// Saved on this Mac; there is no credential to send it with.
    case notEnrolled
    /// Saved on this Mac; the edge refused this Mac's credential.
    case credentialRefused
    /// The service will never take it; the reason in its words.
    case rejected(String)
    /// Saved on this Mac and not delivered yet; delivery retries on its own.
    case waiting(String?)
    /// Not even saved on this Mac.
    case notSaved(String)

    /// One short line for the capture panel.
    public var text: String {
        switch self {
        case .sent: "Sent ✓"
        case .notEnrolled: "Saved, not sent: enroll this Mac in Settings…"
        case .credentialRefused: "Saved, not sent: credential refused. Enroll again in Settings…"
        case .rejected(let reason): "Not sent: \(reason)"
        case .waiting(nil): "Saved on this Mac, still sending. It will keep trying."
        case .waiting: "Saved on this Mac, not sent yet. It will retry."
        case .notSaved(let reason): "Not saved: \(reason)"
        }
    }

    /// The longer reason, where there is one, for a tooltip and the log.
    public var detail: String? {
        if case .waiting(let reason) = self { return reason }
        return nil
    }

    public var isProblem: Bool { self != .sent }
}

/// The Mac's capture: typed notes and audio notes go to capture intake
/// through HumanwareKit, exactly as the iPhone's do. Every capture is saved in
/// the kit's durable queue first and delivered from there by a background
/// upload session, so a note typed offline is sent when the Mac is back. The
/// credential is this Mac's own, from an enrollment code, and the capture
/// address is the host that code names.
@MainActor
public final class MacCapture {
    public let device: CaptureDevice
    public let clientLabel: String
    public let recorder: VoiceRecorder
    /// This Mac's credential, read once at launch and replaced by enrolling.
    public private(set) var credential: DeviceCredential?
    /// Each capture sent from here is reported once.
    public var onNotice: ((CaptureNotice) -> Void)?
    /// A recording ended, by Stop or by interruption, and is saved.
    public var onRecordingEnded: ((RecordingManifest) -> Void)?

    private let directory: URL
    private let credentials: any CredentialStore
    private let session: any UploadSession
    private let patience: Duration
    private let recordings: RecordingStore
    private var queue: CaptureQueue
    private var delivery: CaptureDelivery
    /// Captures sent from here whose outcome has not been reported yet.
    private var watched: Set<String> = []

    /// - Parameters:
    ///   - session: the background upload session in the app, a fake in tests.
    ///     Its completions go to `handle`.
    ///   - patience: how long a capture may travel before the owner is told it is still on its way.
    public init(directory: URL, device: CaptureDevice, clientLabel: String, credentials: any CredentialStore,
                session: any UploadSession, patience: Duration = .seconds(15)) {
        self.directory = directory
        self.device = device
        self.clientLabel = clientLabel
        self.credentials = credentials
        self.session = session
        self.patience = patience
        let credential = try? credentials.load()
        self.credential = credential
        (queue, delivery) = Self.pipeline(directory: directory, credential: credential, device: device,
                                          clientLabel: clientLabel, session: session)
        recordings = RecordingStore(directory: directory.appendingPathComponent("recordings", isDirectory: true))
        recorder = VoiceRecorder(store: recordings)
        recorder.onEnd = { [weak self] manifest in
            guard let self else { return }
            onRecordingEnded?(manifest)
            Task { await self.handOver(watching: manifest.identity.sequenceKey) }
        }
    }

    /// The queue and its delivery for one credential. The address and headers
    /// are fixed per credential, so enrolling builds them again over the same
    /// directory and session. With no credential nothing is ever prepared, so
    /// the placeholder address is never used.
    private static func pipeline(directory: URL, credential: DeviceCredential?, device: CaptureDevice,
                                 clientLabel: String, session: any UploadSession) -> (CaptureQueue, CaptureDelivery) {
        let endpoint = credential?.captureURL
        let client = CaptureClient(endpoint: endpoint ?? URL(string: "https://capture.invalid/capture")!,
                                   credentials: StaticCredentials(endpoint == nil ? [:] : credential?.headers ?? [:]))
        let queue = CaptureQueue(directory: directory.appendingPathComponent("capture-queue", isDirectory: true),
                                 client: client, device: device, clientLabel: clientLabel)
        return (queue, CaptureDelivery(queue: queue, session: session))
    }

    /// At launch: recordings left by a quit or crash are prepared, and what is waiting is sent.
    public func start() async {
        await handOver(watching: nil)
    }

    // MARK: - Captures

    /// Saves a typed note and sends it.
    public func note(_ text: String) async {
        let record: QueuedCapture
        do {
            record = try await queue.enqueue(CaptureDraft(.note(text)))
        } catch {
            onNotice?(.notSaved(error.localizedDescription))
            return
        }
        await send(watching: record.sequenceKey)
    }

    public var isRecording: Bool { recorder.isRecording }

    /// Records at once. Throws with words for the owner when the microphone or storage refuses.
    public func startRecording() async throws {
        try await recorder.start(CaptureIdentity(capturedAt: Date(), device: device, client: clientLabel, context: nil))
    }

    /// Stop means saved on this Mac; sending follows (`recorder.onEnd`).
    public func stopRecording() async {
        if await recorder.stop() == nil { onNotice?(.notSaved("Nothing was recorded.")) }
    }

    /// Encodes finished recordings and hands them to the queue, then sends.
    /// A recording leaves the recordings folder only once the queue holds it,
    /// and the queue removes it only after the service has confirmed it.
    func handOver(watching key: String?) async {
        let left = await recordings.reconcile(into: queue, device: device, client: clientLabel)
        if let key, let stuck = left.first(where: { $0.identity.sequenceKey == key }) {
            onNotice?(.waiting(stuck.problem ?? "The recording could not be prepared yet."))
            await send(watching: nil)
            return
        }
        await send(watching: key)
    }

    /// Hands waiting captures to the session as the owner is here: a refused
    /// credential is tried again and a retry waiting out its backoff goes now.
    func send(watching key: String?) async {
        if let key { watched.insert(key) }
        let result = await delivery.send(now: true)
        guard let key, watched.contains(key) else { return }
        if result.unauthorized { return report(key, credential == nil ? .notEnrolled : .credentialRefused) }
        if let problem = result.problem { return report(key, .waiting(problem)) }
        Task { [weak self, patience] in
            try? await Task.sleep(for: patience)
            await self?.stillTravelling(key)
        }
    }

    private func stillTravelling(_ key: String) async {
        guard watched.contains(key), let record = await queue.record(sequenceKey: key), record.state == .pending else { return }
        report(key, .waiting(record.lastError))
    }

    /// One finished upload from the session.
    public func handle(_ completion: UploadCompletion) async {
        let outcome = CaptureClient.classify(completion.result)
        await delivery.handle(completion)
        guard let key = completion.label, watched.contains(key) else { return }
        switch outcome {
        case .delivered: report(key, .sent)
        case .rejected(let reason, let message): report(key, .rejected(message ?? reason))
        case .unauthorized: report(key, .credentialRefused)
        case .retry(let message): report(key, .waiting(message))
        }
    }

    private func report(_ key: String, _ notice: CaptureNotice) {
        guard watched.remove(key) != nil else { return }
        onNotice?(notice)
    }

    // MARK: - Enrollment

    /// Stores the credential from a pasted enrollment code and sends what was
    /// waiting for it. The capture address is the code's own host; Settings shows it.
    @discardableResult
    public func enroll(code: String) async throws -> DeviceCredential {
        let credential = DeviceCredential(try EnrollmentPayload.parse(code, captureHost: nil))
        try credentials.save(credential)
        use(credential)
        await send(watching: nil)
        return credential
    }

    /// Forgets the credential on this Mac. Revoking it at the edge is the owner's separate step.
    public func unenroll() throws {
        try credentials.remove()
        use(nil)
    }

    private func use(_ credential: DeviceCredential?) {
        self.credential = credential
        (queue, delivery) = Self.pipeline(directory: directory, credential: credential, device: device,
                                          clientLabel: clientLabel, session: session)
    }
}

extension MacCapture {
    /// `~/Library/Application Support/HumanwareOS/Capture`: the queue and recordings.
    public nonisolated static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/HumanwareOS/Capture", isDirectory: true)
    }

    /// `macos/<version> (<build>)`, sent as `client`.
    public nonisolated static func clientLabel(info: [String: Any]) -> String {
        "macos/\(info["CFBundleShortVersionString"] as? String ?? "0") (\(info["CFBundleVersion"] as? String ?? "0"))"
    }

    /// This Mac's name and hardware model (such as `Mac15,3`), which capture intake shows as a laptop.
    public nonisolated static func thisMac() -> CaptureDevice {
        var size = 0
        var model = "Mac"
        if sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 1 {
            var bytes = [CChar](repeating: 0, count: size)
            if sysctlbyname("hw.model", &bytes, &size, nil, 0) == 0 { model = String(cString: bytes) }
        }
        return CaptureDevice(name: Host.current().localizedName ?? ProcessInfo.processInfo.hostName, model: model)
    }
}
