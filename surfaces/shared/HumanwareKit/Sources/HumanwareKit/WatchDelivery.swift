import Foundation

// The Watch sends its own recordings: its own capture queue and background
// upload session, the same code the iPhone uses, so a recording reaches the
// service with the phone left at home. watchOS routes the Watch's URL session
// through the paired iPhone when it is near, and otherwise over a known Wi-Fi
// network or the Watch's cellular connection. The one thing the phone still
// gives the Watch is its credential (`WatchCredentialUpdate`).

/// The iPhone's device credential as it travels to its paired Watch, on
/// WatchConnectivity's application context: the system delivers it once the
/// Watch app runs, and keeps only the latest value, a credential or nil once
/// the iPhone is unenrolled.
public struct WatchCredentialUpdate: Codable, Sendable, Equatable {
    public let credential: DeviceCredential?

    public init(_ credential: DeviceCredential?) { self.credential = credential }

    /// What the iPhone holds now. Throws when its Keychain cannot be read
    /// (before the first unlock); then nothing is sent.
    public init(current store: any CredentialStore) throws { self.init(try store.load()) }

    private static let key = "humanware.credential"

    /// Property-list context for `WCSession.updateApplicationContext(_:)`.
    public var applicationContext: [String: Any] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return [Self.key: (try? encoder.encode(self)) ?? Data()]
    }

    public init?(applicationContext: [String: Any]?) {
        guard let data = applicationContext?[Self.key] as? Data,
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        self = value
    }

    /// Stores the credential on the Watch, or removes the one there. Returns
    /// whether that changed anything.
    @discardableResult
    public func apply(to store: any CredentialStore) throws -> Bool {
        guard (try? store.load()) != credential else { return false }
        if let credential { try store.save(credential) } else { try store.remove() }
        return true
    }
}

/// On the Watch: finished recordings go from the recording store into the
/// Watch's capture queue and up through its background upload session, with
/// the Watch's identity (`watchos/<version> (<build>)`). With no credential
/// everything stays queued and `status` says what to do.
public actor WatchDelivery {
    public struct Status: Sendable, Equatable {
        public var rows: [RecordingRow]
        /// Why nothing is being sent and what to do, when that is the case.
        public var notice: String?
    }

    public static let notEnrolled = "This Watch is not enrolled. Open the iPhone app once near this Watch to send."
    public static let refused = "Your inbox refused this Watch's key. Open the iPhone app near this Watch, and enroll the iPhone again if it asks."
    public static let locked = "Not sending until this Watch is unlocked."

    public nonisolated let queue: CaptureQueue
    public nonisolated let recordings: RecordingStore
    private let credentials: any CredentialStore
    private let delivery: CaptureDelivery
    private let outbox: CaptureStore
    private let device: CaptureDevice
    private let client: String
    private let latest = LatestResult()

    /// - Parameters:
    ///   - directory: the Watch's data directory; the queue is `capture-queue/` in it.
    ///   - onChange: after every dispatch, in the foreground or on a background wake.
    public init(directory: URL, recordings: RecordingStore, endpoint: URL, credentials: any CredentialStore,
                session: any UploadSession, device: CaptureDevice, client: String,
                now: @escaping @Sendable () -> Date = { Date() },
                onChange: @escaping @Sendable () async -> Void = {}) {
        queue = CaptureQueue(directory: directory.appendingPathComponent("capture-queue", isDirectory: true),
                             client: CaptureClient(endpoint: endpoint, credentials: StoredCredentials(store: credentials)),
                             device: device, clientLabel: client, now: now)
        self.recordings = recordings
        self.credentials = credentials
        outbox = CaptureStore(directory: directory.appendingPathComponent("outbox", isDirectory: true))
        self.device = device
        self.client = client
        let latest = latest
        delivery = CaptureDelivery(queue: queue, session: session, onChange: { result in
            latest.set(result)
            await onChange()
        })
    }

    /// Takes in what an earlier build left for the phone, hands finished
    /// recordings to the queue, and sends. Run at launch, after a recording
    /// ends, on a background wake, and coming forward, where `now` is the
    /// owner's presence: a refused credential is tried again and a retry
    /// waiting out its backoff goes at once.
    @discardableResult
    public func handOver(now: Bool = false) async -> DispatchResult {
        await adoptOutbox()
        await recordings.reconcile(into: queue, device: device, client: client)
        return await delivery.send(now: now)
    }

    /// Records one finished upload, as the background session reports it.
    public func handle(_ completion: UploadCompletion) async { await delivery.handle(completion) }

    /// Applies the credential the iPhone sent; a new one is used at once.
    public func receive(_ update: WatchCredentialUpdate) async throws {
        guard try update.apply(to: credentials), update.credential != nil else { return }
        await delivery.send(now: true)
    }

    /// The list, apart from the recording in progress, and what stops sending.
    public func status(excluding active: UUID? = nil) async -> Status {
        let held = (try? await queue.pending()) ?? [], refused = (try? await queue.rejected()) ?? [],
            sent = (try? await queue.delivered()) ?? []
        let rows = RecordingRow.list(recordings: await recordings.list().filter { $0.id != active },
                                     playable: recordings.playableURL, queued: held + refused + sent,
                                     payload: queue.payloadURL)
        let notice: String?
        do {
            if try credentials.load() == nil {
                notice = Self.notEnrolled
            } else {
                let last = latest.value
                notice = last?.unauthorized == true ? Self.refused : last?.problem
            }
        } catch let error as KeychainError where error.status == -25308 { // errSecInteractionNotAllowed
            notice = Self.locked
        } catch {
            notice = "Not sending: this Watch's key cannot be read (\(error))."
        }
        return Status(rows: rows, notice: notice)
    }

    /// An earlier build kept each recording for the phone in `outbox/` as
    /// `<key>.m4a` and `<key>.json` until the phone acknowledged it. One the
    /// phone never acknowledged joins the queue with its own identity; one it
    /// did is the phone's, and is not sent again. Then the outbox copy goes,
    /// media first, so a pass cut short finishes next time. An unreadable
    /// record is left where it is.
    private func adoptOutbox() async {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: outbox.directory.path) else { return }
        for name in names.sorted() where name.hasSuffix(".json") && !name.hasPrefix(".") {
            let key = String(name.dropLast(".json".count))
            guard let data = try? outbox.read(name), let item = try? JSONDecoder().decode(OutboxItem.self, from: data),
                  item.transfer.identity.sequenceKey == key else { continue }
            if item.receivedAt == nil, !(await queue.holds(sequenceKey: key)) {
                let summary = item.transfer.recording
                guard (try? await queue.adopt(item.transfer.identity, media: outbox.url(key + ".m4a"), recording: summary,
                                              location: item.transfer.location)) != nil else { continue }
            }
            try? outbox.remove(key + ".m4a")
            try? outbox.remove(name)
        }
        let left = (try? FileManager.default.contentsOfDirectory(atPath: outbox.directory.path)) ?? []
        for name in left where name.hasPrefix(".tmp-") { try? outbox.remove(name) }
        rmdir(outbox.directory.path) // only once empty: anything left stays
    }

    /// The part of an earlier build's outbox record this needs.
    private struct OutboxItem: Decodable {
        struct Transfer: Decodable {
            let identity: CaptureIdentity
            let recording: RecordingSummary
            let location: CaptureLocation?
        }
        let transfer: Transfer
        /// When the phone acknowledged it holds these bytes.
        let receivedAt: Date?
    }
}

/// The last dispatch's result, written from the delivery's callback.
private final class LatestResult: @unchecked Sendable {
    private let lock = NSLock()
    private var result: DispatchResult?
    var value: DispatchResult? { lock.withLock { result } }
    func set(_ result: DispatchResult) { lock.withLock { self.result = result } }
}
