import Foundation
@testable import HumanwareKit

let testEndpoint = URL(string: "https://capture.example.com/capture")!
let testDevice = CaptureDevice(name: "Test iPhone", model: "iPhone")
let testHeaders = ["CF-Access-Client-Id": "test-id", "CF-Access-Client-Secret": "test-secret"]
let baseDate = Date(timeIntervalSince1970: 1_793_030_592.345) // 2026-10-26T16:03:12.345Z

/// A per-test temporary directory, removed by `cleanup()`.
struct TempDir {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("HumanwareKitTests-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent("queue", isDirectory: true)
    func cleanup() { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    func files() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).filter { $0 != ".queue.lock" && $0 != "uploads" }.sorted()
    }
    func bodies() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.appendingPathComponent("uploads").path)) ?? []).sorted()
    }
}

/// The system's upload daemon, faked. It outlives the queue instances that
/// stand for app processes: tasks stay here across a "kill", finish while no
/// process listens, and are reported to whichever process attaches next. It
/// plays scripted replies in order; unscripted uploads are accepted.
final class FakeUploads: @unchecked Sendable {
    enum Reply: Sendable {
        case http(Int, String, contentType: String = "application/json")
        case failure(URLError.Code)
        /// The server accepted it but the reply never arrived.
        case acceptedThenLost
    }

    struct Upload {
        let session: String
        let task: Int
        let label: String
        let request: URLRequest
        let body: Data
        let bodyFile: URL
        let notBefore: Date?
    }

    /// One process's handle on a session.
    struct Session: UploadSession {
        let identifier: String
        let daemon: FakeUploads
        func upload(_ request: URLRequest, body: URL, label: String, notBefore: Date?) throws -> Int {
            try daemon.start(identifier, request, body: body, label: label, notBefore: notBefore)
        }
        func outstanding() async -> [Int: String] { daemon.outstanding(identifier) }
        func cancel(_ task: Int) { daemon.cancel(task, in: identifier) }
    }

    typealias Handler = @Sendable (UploadCompletion) async -> Void

    private let lock = NSLock()
    private var script: [Reply]
    private var nextTask = 1
    private var accepted = 0
    private var all: [Upload] = []
    private var running: [Int: Upload] = [:]
    /// Finished while no process listened, in order.
    private var unreported: [UploadCompletion] = []
    private var handlers: [String: Handler] = [:]
    private var cancelledTasks: [Int] = []
    /// Whether tasks that finished unheard are still listed as outstanding
    /// until reported. Apple documents neither way, so both are tested.
    var listsUnreported = true
    /// Makes `upload` throw, as a session that cannot take a task would.
    var refuseUploads = false

    init(_ script: [Reply] = []) { self.script = script }

    func session(_ identifier: String = "app") -> Session { Session(identifier: identifier, daemon: self) }

    var uploads: [Upload] { lock.withLock { all } }
    var cancelled: [Int] { lock.withLock { cancelledTasks } }
    func open(_ session: String = "app") -> [Upload] {
        lock.withLock { running.values.filter { $0.session == session }.sorted { $0.task < $1.task } }
    }

    func script(_ replies: [Reply]) { lock.withLock { script += replies } }

    fileprivate func start(_ session: String, _ request: URLRequest, body: URL, label: String, notBefore: Date?) throws -> Int {
        let data = try Data(contentsOf: body)
        return try lock.withLock {
            if refuseUploads { throw URLError(.cancelled) }
            let upload = Upload(session: session, task: nextTask, label: label, request: request, body: data,
                                bodyFile: body, notBefore: notBefore)
            nextTask += 1
            all.append(upload)
            running[upload.task] = upload
            return upload.task
        }
    }

    fileprivate func outstanding(_ session: String) -> [Int: String] {
        lock.withLock {
            var tasks = Dictionary(uniqueKeysWithValues: running.values.filter { $0.session == session }.map { ($0.task, $0.label) })
            if listsUnreported {
                for done in unreported where done.session == session { tasks[done.task] = done.label }
            }
            return tasks
        }
    }

    /// Cancelling a running task finishes it with a cancellation error, as URLSession does.
    fileprivate func cancel(_ task: Int, in session: String) {
        lock.withLock {
            guard let upload = running.removeValue(forKey: task), upload.session == session else { return }
            cancelledTasks.append(task)
            unreported.append(UploadCompletion(session: session, task: task, label: upload.label,
                                               result: .failed(URLError(.cancelled).localizedDescription)))
        }
    }

    /// A process attaches a handler, as creating the background session does;
    /// everything that finished unheard is reported to it first.
    func attach(_ session: String = "app", _ handler: @escaping Handler) async {
        let pending = lock.withLock {
            handlers[session] = handler
            let mine = unreported.filter { $0.session == session }
            unreported.removeAll { $0.session == session }
            return mine
        }
        for completion in pending { await handler(completion) }
    }

    /// The system forgets a task without reporting it, as when the owner
    /// force-quits the app: its uploads are cancelled and never reported.
    func drop(_ task: Int) { lock.withLock { _ = running.removeValue(forKey: task) } }

    /// The process died: nothing listens until the next `attach`.
    func detach(_ session: String = "app") { lock.withLock { handlers[session] = nil } }

    /// Reports cancellations to the attached process (URLSession reports them asynchronously).
    func flush(_ session: String = "app") async {
        let (handler, pending) = lock.withLock { () -> (Handler?, [UploadCompletion]) in
            guard let handler = handlers[session] else { return (nil, []) }
            let mine = unreported.filter { $0.session == session }
            unreported.removeAll { $0.session == session }
            return (handler, mine)
        }
        for completion in pending { await handler?(completion) }
    }

    /// Finishes a running task with the next scripted reply (or `reply`), and
    /// reports it to the attached process, or keeps it for the next one.
    @discardableResult
    func finish(_ task: Int, with reply: Reply? = nil) async -> UploadCompletion? {
        let (completion, handler) = lock.withLock { () -> (UploadCompletion?, Handler?) in
            guard let upload = running.removeValue(forKey: task) else { return (nil, nil) }
            let reply = reply ?? (script.isEmpty ? nil : script.removeFirst()) ?? {
                accepted += 1
                return .http(202, HumanwareKitTests.accepted(accepted))
            }()
            let result: UploadResult = switch reply {
            case .http(let code, let body, let contentType): .response(status: code, contentType: contentType, body: Data(body.utf8))
            case .failure(let code): .failed(URLError(code).localizedDescription)
            case .acceptedThenLost: .failed(URLError(.networkConnectionLost).localizedDescription)
            }
            let completion = UploadCompletion(session: upload.session, task: task, label: upload.label, result: result)
            guard let handler = handlers[upload.session] else {
                unreported.append(completion)
                return (completion, nil)
            }
            return (completion, handler)
        }
        if let completion, let handler { await handler(completion) }
        return completion
    }

    func forms() -> [ParsedForm] {
        uploads.compactMap { ParsedForm.parse($0.body, contentType: $0.request.value(forHTTPHeaderField: "Content-Type") ?? "") }
    }

    func texts() -> [String] { forms().compactMap { $0.field("text") } }
}

extension Array where Element == DeliveryOutcome? {
    var delivered: Int { filter { if case .delivered? = $0 { true } else { false } }.count }
}

/// What the app does, driven to the end: hands everything to the session,
/// then lets the fake system finish each task in order with the script,
/// recording each result and refilling, ignoring backoff, until no task is
/// left. Returns each completion's outcome.
@discardableResult
func deliverAll(_ queue: CaptureQueue, _ uploads: FakeUploads, session name: String = "app",
                limit: Int = 50) async -> [DeliveryOutcome?] {
    let session = uploads.session(name)
    await queue.dispatch(session, now: true)
    var outcomes: [DeliveryOutcome?] = []
    while outcomes.count < limit, let next = uploads.open(name).first {
        guard let completion = await uploads.finish(next.task) else { break }
        outcomes.append(await queue.complete(completion, session: session))
        await queue.dispatch(session)
    }
    return outcomes
}

func accepted(_ number: Int) -> String { #"{"status":"accepted","captureId":"cap-\#(number)","message":"Sent ✓"}"# }
let duplicateBody = #"{"status":"duplicate","captureId":"cap-1","message":"Already sent ✓"}"#

func response(_ code: Int, _ contentType: String = "application/json") -> HTTPURLResponse {
    HTTPURLResponse(url: testEndpoint, statusCode: code, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": contentType])!
}

/// A one-shot latch: `wait()` suspends until `open()`.
actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

struct NotEnrolled: CaptureCredentialProvider {
    func headers() async throws -> [String: String] { throw CaptureError.notEnrolled }
}

func makeQueue(_ dir: TempDir, credentials: any CaptureCredentialProvider = StaticCredentials(testHeaders),
               device: CaptureDevice = testDevice, clientLabel: String = "ios/1.0 (12)",
               now: Date = baseDate, random: Double = 0.5,
               uninterrupted: @escaping Uninterrupted = CaptureQueue.holdingProcessAwake) -> CaptureQueue {
    CaptureQueue(
        directory: dir.url,
        client: CaptureClient(endpoint: testEndpoint, credentials: credentials),
        device: device, clientLabel: clientLabel,
        now: { now }, random: { random }, uninterrupted: uninterrupted)
}

func dictation(_ text: String, at offset: TimeInterval = 0) -> CaptureDraft {
    CaptureDraft(.dictation(text), capturedAt: baseDate.addingTimeInterval(offset))
}

/// The whole multipart body for a record, as the client would upload it.
func formBody(_ item: QueuedCapture, payload: Data?, boundary: String = "test-boundary") throws -> (CaptureForm, Data) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("HumanwareKitTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    var payloadFile: URL?
    if let payload {
        payloadFile = dir.appendingPathComponent("payload")
        try payload.write(to: payloadFile!)
    }
    let form = CaptureForm(item, boundary: boundary)
    try form.write(payloadFile: payloadFile, to: dir.appendingPathComponent("body"))
    return (form, try Data(contentsOf: dir.appendingPathComponent("body")))
}

/// Puts bytes in a recording store's directory as a finished recording's media
/// and adopts them, as `RecordingStore.reconcile` does.
@discardableResult
func adoptAudio(_ bytes: Data, into queue: CaptureQueue, dir: TempDir, at offset: TimeInterval = 0,
                device: CaptureDevice = testDevice, context: String? = nil) async throws -> QueuedCapture {
    let identity = CaptureIdentity(capturedAt: baseDate.addingTimeInterval(offset), device: device,
                                   client: "ios/1.0 (12)", context: context)
    let media = dir.url.deletingLastPathComponent().appendingPathComponent("recordings/\(identity.sequenceKey).m4a")
    try FileManager.default.createDirectory(at: media.deletingLastPathComponent(), withIntermediateDirectories: true)
    try bytes.write(to: media)
    return try await queue.adopt(identity, media: media, recording: RecordingSummary(duration: 1, interruption: nil), location: nil)
}

// MARK: - A minimal multipart parser, independent of the encoder.

struct ParsedPart: Equatable {
    var name: String
    var fileName: String?
    var contentType: String?
    var data: Data
}

struct ParsedForm: Equatable {
    var boundary: String
    var parts: [ParsedPart]

    func field(_ name: String) -> String? {
        parts.first { $0.name == name && $0.fileName == nil }.map { String(decoding: $0.data, as: UTF8.self) }
    }
    func fields(_ name: String) -> [String] {
        parts.filter { $0.name == name && $0.fileName == nil }.map { String(decoding: $0.data, as: UTF8.self) }
    }
    func file(_ name: String) -> ParsedPart? { parts.first { $0.name == name && $0.fileName != nil } }

    static func parse(_ body: Data, contentType: String) -> ParsedForm? {
        guard contentType.hasPrefix("multipart/form-data; boundary="),
              let boundary = contentType.components(separatedBy: "boundary=").last else { return nil }
        let crlf = Data("\r\n".utf8)
        var pieces: [Data] = []
        var rest = crlf + body
        let delimiter = Data("\r\n--\(boundary)".utf8)
        while let range = rest.range(of: delimiter) {
            pieces.append(rest[rest.startIndex..<range.lowerBound])
            rest = Data(rest[range.upperBound...])
        }
        guard pieces.first?.isEmpty == true, rest == Data("--\r\n".utf8) else { return nil }
        var parts: [ParsedPart] = []
        for piece in pieces.dropFirst() {
            let piece = Data(piece)
            guard piece.starts(with: crlf),
                  let split = piece.range(of: Data("\r\n\r\n".utf8)) else { return nil }
            let head = String(decoding: piece[piece.startIndex + 2..<split.lowerBound], as: UTF8.self)
            var part = ParsedPart(name: "", data: Data(piece[split.upperBound...]))
            for line in head.components(separatedBy: "\r\n") {
                if line.hasPrefix("Content-Type: ") { part.contentType = String(line.dropFirst(14)) }
                if line.hasPrefix("Content-Disposition: form-data") {
                    let params = parameters(line)
                    part.name = params["name"] ?? ""
                    part.fileName = params["filename"]
                }
            }
            parts.append(part)
        }
        return ParsedForm(boundary: boundary, parts: parts)
    }

    /// Parses `; key="quoted \"value\""` parameters with backslash escapes.
    private static func parameters(_ line: String) -> [String: String] {
        var result: [String: String] = [:]
        var chars = Array(line)[...]
        while let semi = chars.firstIndex(of: ";") {
            chars = chars[(semi + 1)...].drop { $0 == " " }
            guard let eq = chars.firstIndex(of: "="), chars[(eq + 1)...].first == "\"" else { break }
            let key = String(chars[..<eq])
            var value = ""
            var index = eq + 2
            while index < chars.endIndex, chars[index] != "\"" {
                if chars[index] == "\\" { index += 1 }
                value.append(chars[index])
                index += 1
            }
            result[key] = value
            chars = chars[(index + 1)...]
        }
        return result
    }
}
