import Foundation

// Delivery of video sessions to the private video address, one signed `PUT`
// per take and then one for the manifest, each carried by the system's
// background upload session from the file itself. Takes are gigabytes, so
// this is not the capture queue: nothing is copied or held in memory, and
// one upload runs at a time so a session finishes before the next begins.

/// One request of a session's delivery.
enum VideoStep: Equatable {
    case take(Int)
    case manifest

    /// The step as it appears in a task's label and a claim.
    var label: String {
        switch self {
        case .take(let index): "take/\(index)"
        case .manifest: "manifest"
        }
    }

    init?(label: String) {
        if label == "manifest" { self = .manifest; return }
        guard label.hasPrefix("take/"), let index = Int(label.dropFirst(5)), (1...VideoSessionStore.maximumTakes).contains(index) else { return nil }
        self = .take(index)
    }

    var words: String {
        switch self {
        case .take(let index): "take \(index)"
        case .manifest: "the session's details"
        }
    }
}

/// How one answer reads, before the session's record acts on it.
enum VideoOutcome: Equatable {
    /// A take is stored (201), or was already (200).
    case stored
    /// The manifest answered 200: the session is final.
    case complete
    /// The manifest answered 202: these takes are still missing.
    case missing([Int])
    /// The service will not accept this session as it is.
    case refused(reason: String, message: String)
    /// The manifest answered 409 session_complete: the mini already holds every take and
    /// the finished session, with other details. The footage is safe, so this is delivered.
    case alreadyComplete
    /// The body arrived and did not match its digest.
    case damaged
    /// The pairing is missing, wrong or revoked; retrying will not help.
    case unauthorized
    /// Transient: try again later. The sentence says why.
    case retry(String)
}

/// Where delivery stands after a pass.
public struct VideoDispatch: Equatable, Sendable {
    /// Uploads handed to the session in this pass.
    public var started: Int
    /// Sessions with an upload the system is carrying, or waiting out a retry's backoff.
    public var uploading: Int
    /// Sessions not yet confirmed or refused, including those uploading.
    public var pending: Int
    /// This device holds a pairing.
    public var paired: Bool
    /// The service refused the pairing: nothing more is sent until the owner is back.
    public var unauthorized: Bool
    /// Why nothing could be sent at all, when that is the case.
    public var problem: String?
}

/// Sends sessions in the order they were started and acts on each answer.
/// Completions are recorded in whatever process the system delivers them to;
/// each frees the slot that the next upload takes at once.
public actor VideoDelivery {
    private let store: VideoSessionStore
    private let pairing: any PairingStore
    private let session: any UploadSession
    private let policy: RetryPolicy
    private let now: @Sendable () -> Date
    private let random: @Sendable () -> Double
    private let onChange: @Sendable (VideoDispatch) async -> Void
    private var reconciled: Task<Void, Never>?
    /// Sessions whose Saved screen is showing: their manifest waits, so a note being typed is not left behind.
    private var held: Set<String> = []

    public init(store: VideoSessionStore, pairing: any PairingStore, session: any UploadSession, policy: RetryPolicy = .init(),
                now: @escaping @Sendable () -> Date = { Date() }, random: @escaping @Sendable () -> Double = { Double.random(in: 0...1) },
                onChange: @escaping @Sendable (VideoDispatch) async -> Void = { _ in }) {
        self.store = store
        self.pairing = pairing
        self.session = session
        self.policy = policy
        self.now = now
        self.random = random
        self.onChange = onChange
    }

    /// Reconciles with the tasks the system still holds (once per process), then sends what is waiting.
    @discardableResult
    public func start() async -> VideoDispatch {
        await reconcileOnce()
        return await send(now: false)
    }

    /// Hands the next session's next request to the system. `now` is the
    /// owner's presence (the app came forward, Retry, pairing): a retry
    /// waiting out its backoff starts at once, and a refused pairing is tried again.
    @discardableResult
    public func send(now owner: Bool) async -> VideoDispatch {
        await reconcileOnce()
        let result = dispatch(owner: owner)
        await onChange(result)
        return result
    }

    /// The session's Saved screen is showing: its takes go on, its manifest waits.
    public func holdManifest(_ id: String) { held.insert(id) }

    /// The Saved screen is gone (Done, or the app left): the manifest may go.
    @discardableResult
    public func releaseManifest(_ id: String) async -> VideoDispatch {
        held.remove(id)
        return await send(now: false)
    }

    /// The label or note changed: a manifest already travelling carries the old words, so it is called back and sent again.
    public func edited(_ id: String) async {
        if let record = store.record(id), let claim = record.delivery.claim, claim.step == VideoStep.manifest.label {
            session.cancel(claim.task)
            release(record)
        }
        await send(now: false)
    }

    /// The owner's Retry on a refused session.
    public func retry(_ id: String) async {
        store.retry(id)
        await send(now: true)
    }

    /// Deletes a session: its running upload is cancelled first, then its files are removed.
    public func discard(_ id: String) async throws {
        if let claim = store.record(id)?.delivery.claim { session.cancel(claim.task) }
        held.remove(id)
        try store.discard(id)
        await onChange(dispatch(owner: false))
    }

    /// The share of each uploading session's bytes the service has, by session.
    public func progress() async -> [String: Double] {
        let fractions = await session.progress()
        var shares: [String: Double] = [:]
        for record in store.sessions() {
            guard let claim = record.delivery.claim, let done = fractions[claim.task], record.totalBytes > 0 else { continue }
            let stored = record.takes.filter { record.delivery.storedTakes.contains($0.index) }.reduce(Int64(0)) { $0 + $1.bytes }
            var current = 0.0
            if case .take(let index)? = VideoStep(label: claim.step), let take = record.takes.first(where: { $0.index == index }) {
                current = Double(take.bytes) * min(max(done, 0), 1)
            }
            shares[record.id] = min(0.99, (Double(stored) + current) / Double(record.totalBytes))
        }
        return shares
    }

    // MARK: - Passes

    private func reconcileOnce() async {
        if reconciled == nil {
            let work = Task { await self.reconcile() }
            reconciled = work
        }
        await reconciled?.value
    }

    /// A claim whose task is gone (the app was force-quit, the system dropped
    /// it) is released so the session is sent again; a task no claim knows (a
    /// crash between starting it and recording the claim) is cancelled.
    private func reconcile() async {
        let tasks = await session.outstanding()
        var claimed = Set<Int>()
        for record in store.sessions() {
            guard let claim = record.delivery.claim else { continue }
            let label = record.id + "/" + claim.step
            if claim.session == session.identifier, tasks[claim.task] == label, !record.isDelivered, record.delivery.refusal == nil {
                claimed.insert(claim.task)
            } else {
                release(record)
            }
        }
        for task in tasks.keys where !claimed.contains(task) { session.cancel(task) }
        store.sweepBodies()
    }

    private func dispatch(owner: Bool) -> VideoDispatch {
        store.removeExpired()
        if owner { store.setPaused(false) }
        let at = now()
        var device: PairedDevice?
        var problem: String?
        do { device = try pairing.load() } catch { problem = "The pairing cannot be read yet. It is tried again when this iPhone is unlocked." }
        if owner {
            // A retry waiting out its backoff goes now.
            for record in open() {
                guard let claim = record.delivery.claim, let notBefore = claim.notBefore, notBefore > at else { continue }
                session.cancel(claim.task)
                release(record)
            }
        }
        let paused = store.isPaused
        var started = 0
        var records = open()
        if let device, !paused {
            if !records.contains(where: { $0.delivery.claim != nil }) {
                for record in records {
                    guard let step = nextStep(record), start(record, step, device: device, notBefore: nil) else { continue }
                    started = 1
                    break
                }
                records = open()
            }
        }
        return VideoDispatch(started: started, uploading: records.filter { $0.delivery.claim != nil }.count, pending: records.count,
                             paired: device != nil, unauthorized: paused, problem: problem)
    }

    /// Sessions that are over, not yet confirmed and not refused.
    private func open() -> [VideoSessionRecord] {
        store.sessions().filter { $0.phase == .saved && !$0.isDelivered && $0.delivery.refusal == nil }
    }

    /// The first take the service does not have, else the manifest, which
    /// waits while the session's Saved screen is showing.
    private func nextStep(_ record: VideoSessionRecord) -> VideoStep? {
        if let take = record.takes.first(where: { !record.delivery.storedTakes.contains($0.index) }) { return .take(take.index) }
        return held.contains(record.id) ? nil : .manifest
    }

    /// Builds the signed request, starts its task, then commits the claim. A
    /// failure at any step leaves the session unclaimed, its body removed.
    @discardableResult
    private func start(_ record: VideoSessionRecord, _ step: VideoStep, device: PairedDevice, notBefore: Date?) -> Bool {
        guard let base = VideoRules.videoBase(captureURL: device.captureURL) else {
            refuse(record, reason: "bad_address", message: "This iPhone's pairing has no usable address for video.")
            return false
        }
        var url = base.appendingPathComponent(record.id)
        let file: URL, contentType: String
        var bodyName: String?
        switch step {
        case .take(let index):
            guard let take = record.takes.first(where: { $0.index == index }) else { return false }
            file = store.takeURL(record.id, index)
            let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value
            guard size == take.bytes else {
                refuse(record, reason: "file_missing", message: "The file for take \(index) is missing or changed on this iPhone.")
                return false
            }
            url = url.appendingPathComponent("takes").appendingPathComponent(String(index))
            contentType = "video/quicktime"
        case .manifest:
            guard let manifest = record.manifest, let data = try? manifest.encoded(), let name = try? store.writeBody(data, for: record.id) else {
                return false
            }
            bodyName = name
            file = store.bodyURL(record.id, name)
            contentType = "application/json"
        }
        do {
            let digest = try DeviceSignature.digest(of: file)
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 300)
            request.httpMethod = "PUT"
            // Also on the request: the session says it too, but only this can be seen in a test.
            request.allowsCellularAccess = false
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue(device.deviceId, forHTTPHeaderField: DeviceSignature.deviceHeader)
            request.setValue(digest, forHTTPHeaderField: DeviceSignature.digestHeader)
            let canonical = DeviceSignature.canonical(method: "PUT", path: url.path, deviceId: device.deviceId,
                                                      contentType: contentType, digest: digest)
            request.setValue(try device.key.sign(canonical).base64EncodedString(), forHTTPHeaderField: DeviceSignature.signatureHeader)
            let task = try session.upload(request, body: file, label: record.id + "/" + step.label, notBefore: notBefore)
            let claim = VideoUploadClaim(session: session.identifier, task: task, step: step.label, body: bodyName, since: now(),
                                         notBefore: notBefore)
            guard store.change(record.id, { $0.delivery.claim = claim }) != nil else {
                session.cancel(task)
                if let bodyName { store.removeBody(record.id, bodyName) }
                return false
            }
            return true
        } catch {
            if let bodyName { store.removeBody(record.id, bodyName) }
            store.change(record.id) { $0.delivery.lastError = "Could not prepare the upload: \(error.localizedDescription)" }
            return false
        }
    }

    /// Drops a session's claim and its body file. Its task, if any, is no longer listened to.
    private func release(_ record: VideoSessionRecord) {
        guard let claim = record.delivery.claim else { return }
        if let body = claim.body { store.removeBody(record.id, body) }
        store.change(record.id) { $0.delivery.claim = nil }
    }

    /// The service confirmed this step through an older task, so the newer task for the same step is not needed.
    private func dropClaim(of record: VideoSessionRecord, ifStep step: VideoStep) {
        guard let claim = record.delivery.claim, claim.step == step.label, claim.session == session.identifier else { return }
        session.cancel(claim.task)
        release(record)
    }

    private func refuse(_ record: VideoSessionRecord, reason: String, message: String) {
        store.change(record.id) { $0.delivery.refusal = VideoRefusal(reason: reason, message: message); $0.delivery.claim = nil }
    }

    // MARK: - Answers

    /// Records one finished upload and sends what comes next.
    public func handle(_ completion: UploadCompletion) async {
        record(completion)
        await onChange(dispatch(owner: false))
    }

    private func record(_ completion: UploadCompletion) {
        guard let label = completion.label, label.count > 33, let slash = label.firstIndex(of: "/"),
              let step = VideoStep(label: String(label[label.index(after: slash)...])) else { return }
        let id = String(label[..<slash])
        guard let record = store.record(id) else { return }
        let outcome = Self.classify(completion.result, step: step, take: step.takeIndex.flatMap { index in record.takes.first { $0.index == index } })
        let current = record.delivery.claim.map { $0.session == completion.session && $0.task == completion.task } ?? false
        guard current else {
            // A confirmation is honoured even from a task the record had given up on.
            switch (outcome, step) {
            case (.stored, .take(let index)) where !record.isDelivered && !record.delivery.storedTakes.contains(index):
                dropClaim(of: record, ifStep: step)
                store.change(id) { $0.delivery.storedTakes.append(index); $0.delivery.damaged = 0 }
            case (.complete, .manifest) where !record.isDelivered:
                dropClaim(of: record, ifStep: step)
                store.change(id) { $0.delivery.deliveredAt = self.now(); $0.delivery.lastError = nil }
            default:
                break
            }
            return
        }
        release(record)
        let at = now()
        switch outcome {
        case .stored:
            store.change(id) {
                if !$0.delivery.storedTakes.contains(step.takeIndex ?? 0), let index = step.takeIndex { $0.delivery.storedTakes.append(index) }
                $0.delivery.lastError = nil
                $0.delivery.damaged = 0
            }
        case .complete:
            store.change(id) { $0.delivery.deliveredAt = at; $0.delivery.lastError = nil; $0.delivery.attempts = 0 }
        case .missing(let takes):
            let updated = store.change(id) {
                $0.delivery.storedTakes.removeAll { takes.contains($0) }
                $0.delivery.attempts += 1
                $0.delivery.lastError = takes.isEmpty ? "Your mini has not got every part of this session yet." : nil
            }
            // Sent again at once the first time round; a mini that keeps asking waits its turn.
            if let updated, updated.delivery.attempts >= 2 { restart(updated, backoff: true) }
        case .alreadyComplete:
            store.change(id) {
                $0.delivery.deliveredAt = at
                $0.delivery.lateChange = true
                $0.delivery.lastError = nil
                $0.delivery.attempts = 0
                $0.events.append(VideoEvent(at: VideoRules.iso(at), kind: "late-change",
                                            detail: "The mini already had the finished session; a later tag or note did not reach it."))
            }
        case .refused(let reason, let message):
            store.change(id) { $0.delivery.refusal = VideoRefusal(reason: reason, message: message) }
        case .unauthorized:
            store.setPaused(true)
            store.change(id) { $0.delivery.lastError = "Your mini did not accept this iPhone's pairing." }
        case .damaged:
            let updated = store.change(id) { $0.delivery.damaged += 1; $0.delivery.attempts += 1 }
            if let updated, updated.delivery.damaged >= 3 {
                refuse(updated, reason: "body_mismatch", message: "This file keeps arriving damaged. Try again on another Wi-Fi network.")
            } else if let updated {
                store.change(id) { $0.delivery.lastError = "The file arrived damaged, so it is being sent again." }
                restart(updated, backoff: true)
            }
        case .retry(let message):
            let updated = store.change(id) { $0.delivery.attempts += 1; $0.delivery.lastError = message }
            if let updated { restart(updated, backoff: true) }
        }
    }

    /// Starts the session's next request on the same system session, which
    /// waits out the backoff while the app is suspended.
    private func restart(_ record: VideoSessionRecord, backoff: Bool) {
        guard !store.isPaused, let device = try? pairing.load(), let step = nextStep(record) else { return }
        let delay = backoff ? policy.delay(attempt: record.delivery.attempts, random: random()) : 0
        start(record, step, device: device, notBefore: delay > 0 ? now().addingTimeInterval(delay) : nil)
    }

    // MARK: - Reading the answer

    private struct Reply: Decodable {
        var status: String?
        var error: String?
        var sha256: String?
        var missingTakes: [Int]?
        var takes: [Int]?
    }

    /// How an upload ended, as the session acts on it.
    static func classify(_ result: UploadResult, step: VideoStep, take: VideoTake?) -> VideoOutcome {
        let code: Int, contentType: String?, data: Data
        switch result {
        case .failed(let message): return .retry("Your mini could not be reached (\(message)). It is tried again.")
        case .response(let status, let type, let body): (code, contentType, data) = (status, type, body)
        }
        let reply = try? JSONDecoder().decode(Reply.self, from: data)
        let json = contentType?.lowercased().contains("json") == true
        switch code {
        case 200..<300:
            // A 2xx HTML page is the edge's login page: a background session follows redirects itself.
            if isHTML(data, contentType) { return .unauthorized }
            switch step {
            case .take:
                guard code == 200 || code == 201 else { break }
                if let sha = reply?.sha256, let take, sha != take.sha256 {
                    return .refused(reason: "take_conflict", message: "Your mini holds a different \(step.words) than this iPhone's.")
                }
                // The system may hand back the status without its body, for a task that finished while no process held the session.
                if ["stored", "duplicate"].contains(reply?.status ?? "") || (data.isEmpty && json) { return .stored }
            case .manifest:
                if code == 200, reply?.status == "complete" || (data.isEmpty && json) { return .complete }
                // A 202 whose body was lost still says takes are missing, though not which.
                if code == 202, reply?.status == "accepted" || (data.isEmpty && json) { return .missing(reply?.missingTakes ?? []) }
            }
            return .retry("Your mini's answer was not one this app knows (HTTP \(code)). It is tried again.")
        case 300..<400, 401, 403:
            return .unauthorized
        case 400:
            if reply?.error == "body_mismatch" { return .damaged }
            return .refused(reason: reply?.error ?? "http-400", message: "Your mini could not read \(step.words) (\(reply?.error ?? "HTTP 400")).")
        case 409:
            switch reply?.error {
            case "take_conflict":
                return .refused(reason: "take_conflict", message: "Your mini already has a different \(step.words) for this session.")
            case "session_complete":
                // On the manifest the footage is safe on the mini; on a take it is a new take after completion.
                if case .manifest = step { return .alreadyComplete }
                return .refused(reason: "session_complete", message: "Your mini had already finished this session, so \(step.words) was not added.")
            case "take_mismatch":
                let which = (reply?.takes ?? []).map { "take \($0)" }.joined(separator: ", ")
                return .refused(reason: "take_mismatch", message: "Your mini's copy of \(which.isEmpty ? "a take" : which) differs from this iPhone's.")
            default:
                return .refused(reason: reply?.error ?? "http-409", message: "Your mini refused \(step.words) (\(reply?.error ?? "HTTP 409")).")
            }
        case 413:
            return .refused(reason: "oversized", message: "\(step.words.prefix(1).uppercased() + step.words.dropFirst()) is bigger than your mini accepts.")
        case 415:
            return .refused(reason: "unsupported_video", message: "Your mini does not recognise \(step.words) as a movie.")
        case 507:
            return .refused(reason: "insufficient_storage", message: "Your mini is almost out of room. Free some space on it, then tap Retry.")
        default: // 408, 429, 5xx, and anything unexpected
            return .retry("Your mini did not take it yet (HTTP \(code)). It is tried again.")
        }
    }

    private static func isHTML(_ data: Data, _ contentType: String?) -> Bool {
        if contentType?.lowercased().contains("html") == true { return true }
        return data.first(where: { ![0x20, 0x09, 0x0A, 0x0D].contains($0) }) == UInt8(ascii: "<")
    }
}

extension VideoStep {
    var takeIndex: Int? { if case .take(let index) = self { index } else { nil } }
}
