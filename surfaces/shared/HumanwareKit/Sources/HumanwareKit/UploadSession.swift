import Foundation

// Delivery runs on a background `URLSession`: the system's daemon carries each
// upload from a file, so it continues while the app is suspended and finishes
// after the app is killed by the system; the app is relaunched to hear the
// result. The queue sees the session through `UploadSession`, so all of the
// bookkeeping is tested on macOS with a fake.

/// How an upload ended, before the queue reads it.
public enum UploadResult: Sendable, Equatable {
    /// The service answered.
    case response(status: Int, contentType: String?, body: Data)
    /// No answer: offline, timed out, cancelled, the body file unreadable.
    case failed(String)
}

/// One finished upload task, as its session reports it.
public struct UploadCompletion: Sendable, Equatable {
    /// The session's identifier.
    public let session: String
    public let task: Int
    /// The task's label: the record's sequence key.
    public let label: String?
    public let result: UploadResult

    public init(session: String, task: Int, label: String?, result: UploadResult) {
        self.session = session
        self.task = task
        self.label = label
        self.result = result
    }
}

/// A session of upload tasks owned by the system, which outlive this process.
/// `upload` and `cancel` are synchronous because the queue calls them while
/// holding its lock.
public protocol UploadSession: Sendable {
    /// Unique per process kind (the app, the share extension).
    var identifier: String { get }
    /// Starts uploading the file `body`, no earlier than `notBefore`, and
    /// returns the task's identifier. The file must stay until the task ends.
    func upload(_ request: URLRequest, body: URL, label: String, notBefore: Date?) throws -> Int
    /// Tasks the system still holds for this session, task identifier to label.
    func outstanding() async -> [Int: String]
    func cancel(_ task: Int)
    /// How much of each running task's body the system has sent, 0 to 1, by task identifier.
    func progress() async -> [Int: Double]
}

extension UploadSession {
    /// Sessions that cannot say show no progress.
    public func progress() async -> [Int: Double] { [:] }
}

/// The production session: `URLSessionConfiguration.background`, uploads
/// from files only, as background sessions require. Response bytes are
/// gathered per task and handed over with the completion, in order, on one
/// serial chain; the system's completion handler from
/// `application(_:handleEventsForBackgroundURLSession:completionHandler:)` is
/// called only after every completion delivered before it has been recorded.
///
/// Compiled for iOS, watchOS and macOS; never run against the service on a device.
public final class BackgroundUploadSession: NSObject, UploadSession, URLSessionDataDelegate, @unchecked Sendable {
    public typealias Handler = @Sendable (UploadCompletion) async -> Void

    public let identifier: String
    private let sharedContainer: String?
    private let allowsCellularAccess: Bool
    private let lock = NSLock()
    private var session: URLSession?
    private var handler: Handler?
    private var received: [Int: Data] = [:]
    private var chain: Task<Void, Never>?
    private var finishHandlers: [@Sendable () -> Void] = []
    private var eventsFinished = false

    /// - Parameters:
    ///   - sharedContainer: the App Group, required for an extension's session.
    ///   - allowsCellularAccess: false keeps the session to Wi-Fi, as video sessions need.
    public init(identifier: String, sharedContainer: String?, allowsCellularAccess: Bool = true) {
        self.identifier = identifier
        self.sharedContainer = sharedContainer
        self.allowsCellularAccess = allowsCellularAccess
    }

    /// Creates the session, which starts delivering events, including those of
    /// tasks that finished while no process held it. Call once, early in launch.
    public func activate(_ handler: @escaping Handler) {
        lock.withLock {
            guard session == nil else { return }
            self.handler = handler
            let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
            configuration.sharedContainerIdentifier = sharedContainer
            configuration.isDiscretionary = false
            configuration.allowsCellularAccess = allowsCellularAccess
            configuration.sessionSendsLaunchEvents = true
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        }
    }

    /// Calls `done` on the main thread once every event delivered so far has
    /// been recorded; pass the handler the system gave the app delegate. The
    /// session may finish its events before or after the app delegate hears
    /// of them, so whichever comes second calls it.
    public func whenEventsFinish(_ done: @escaping @Sendable () -> Void) {
        then { [self] in
            let call = lock.withLock {
                guard eventsFinished else { finishHandlers.append(done); return false }
                eventsFinished = false
                return true
            }
            if call { await MainActor.run { done() } }
        }
    }

    private var current: URLSession {
        get throws {
            guard let session = lock.withLock({ session }) else { throw URLError(.cancelled) }
            return session
        }
    }

    public func upload(_ request: URLRequest, body: URL, label: String, notBefore: Date?) throws -> Int {
        let task = try current.uploadTask(with: request, fromFile: body)
        task.taskDescription = label
        if let notBefore { task.earliestBeginDate = notBefore }
        task.resume()
        return task.taskIdentifier
    }

    public func outstanding() async -> [Int: String] {
        guard let session = try? current else { return [:] }
        return Dictionary(await session.allTasks.map { ($0.taskIdentifier, $0.taskDescription ?? "") },
                          uniquingKeysWith: { first, _ in first })
    }

    public func progress() async -> [Int: Double] {
        guard let session = try? current else { return [:] }
        return Dictionary(await session.allTasks.compactMap { task in
            task.countOfBytesExpectedToSend > 0
                ? (task.taskIdentifier, Double(task.countOfBytesSent) / Double(task.countOfBytesExpectedToSend)) : nil
        }, uniquingKeysWith: { first, _ in first })
    }

    public func cancel(_ task: Int) {
        (try? current)?.getAllTasks { tasks in tasks.first { $0.taskIdentifier == task }?.cancel() }
    }

    // MARK: URLSessionDataDelegate

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.withLock { received[dataTask.taskIdentifier, default: Data()].append(data) }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let body = lock.withLock { received.removeValue(forKey: task.taskIdentifier) } ?? Data()
        let result: UploadResult
        if let error {
            result = .failed(error.localizedDescription)
        } else if let http = task.response as? HTTPURLResponse {
            result = .response(status: http.statusCode, contentType: http.value(forHTTPHeaderField: "Content-Type"), body: body)
        } else {
            result = .failed("No response")
        }
        let completion = UploadCompletion(session: identifier, task: task.taskIdentifier, label: task.taskDescription, result: result)
        then { [handler = lock.withLock { handler }] in await handler?(completion) }
    }

    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        then { [self] in
            let handlers = lock.withLock {
                defer { finishHandlers.removeAll() }
                eventsFinished = finishHandlers.isEmpty
                return finishHandlers
            }
            if !handlers.isEmpty { await MainActor.run { handlers.forEach { $0() } } }
        }
    }

    /// Runs `work` after everything chained before it.
    private func then(_ work: @escaping @Sendable () async -> Void) {
        lock.withLock {
            let previous = chain
            chain = Task {
                await previous?.value
                await work()
            }
        }
    }
}

/// Delivery for one process: its upload session and the shared queue.
/// Completions are recorded in whatever process the system delivers them to,
/// and each frees a slot that the next item takes at once, so the queue keeps
/// moving while the app is in the background.
public actor CaptureDelivery {
    public let queue: CaptureQueue
    public let session: any UploadSession
    private let onChange: @Sendable (DispatchResult) async -> Void
    private var reconciled: Task<Void, Never>?

    public init(queue: CaptureQueue, session: any UploadSession,
                onChange: @escaping @Sendable (DispatchResult) async -> Void = { _ in }) {
        self.queue = queue
        self.session = session
        self.onChange = onChange
    }

    /// Reconciles the queue with the tasks the system still holds for this
    /// session (once per process), then sends what is waiting.
    @discardableResult
    public func start() async -> DispatchResult {
        await reconcileOnce()
        return await send(now: false)
    }

    /// Hands waiting captures to the session. `now` is the owner's presence
    /// (the app came forward, Retry, enrollment, the network returned): a
    /// retry waiting out its backoff starts at once, and a refused credential
    /// is tried again.
    @discardableResult
    public func send(now: Bool) async -> DispatchResult {
        await reconcileOnce()
        let result = await queue.dispatch(session, now: now)
        await onChange(result)
        return result
    }

    /// Records one finished upload; the freed slot is filled.
    public func handle(_ completion: UploadCompletion) async {
        await queue.complete(completion, session: session)
        await onChange(await queue.dispatch(session, now: false))
    }

    private func reconcileOnce() async {
        if reconciled == nil {
            let queue = queue, session = session
            reconciled = Task { await queue.reconcile(session) }
        }
        await reconciled?.value
    }
}
