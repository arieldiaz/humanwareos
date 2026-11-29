import Foundation
import HumanwareKit
import HumanwareShared
import Network
import Observation

/// The app's view of the capture queue: what is waiting, what was refused, and
/// whether this device can send at all. Every capture goes to the durable queue
/// first and is delivered from there, so the screen never waits on the network.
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
    public private(set) var status: Status = .idle
    public private(set) var enrolledDevice: String?
    /// Last thing worth telling the owner, such as "Sent" or why saving failed.
    public private(set) var notice: String?
    /// Selected context id; nil is the default inbox.
    public var context: String?

    public let environment: CaptureEnvironment
    private var runner: Task<Void, Never>?
    private var generation = 0
    /// Set when `send` is called during a pass, so a capture queued just as the pass ends is not left waiting.
    private var askedAgain = false
    private let monitor = NWPathMonitor()

    public init(environment: CaptureEnvironment) {
        self.environment = environment
        enrolledDevice = (try? environment.credentials.load())?.device
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in self?.send() }
        }
        monitor.start(queue: .global(qos: .utility))
    }

    public var contexts: [CaptureContext] { environment.configuration.contexts }

    /// Queues a capture durably, then starts delivery. Returns false when it could not be saved.
    @discardableResult
    public func capture(_ content: CaptureDraft.Content, note: String? = nil, location: CaptureLocation? = nil) async -> Bool {
        do {
            try await environment.queue.enqueue(CaptureDraft(content, note: note, context: context, location: location))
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
        pending = (try? await environment.queue.pending()) ?? []
        rejected = (try? await environment.queue.rejected()) ?? []
    }

    public func discard(_ item: QueuedCapture) async {
        try? await environment.queue.discard(item.id)
        await refresh()
    }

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
