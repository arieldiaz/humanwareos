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
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).filter { $0 != ".drain.lock" }.sorted()
    }
}

/// Records requests and plays scripted replies; unscripted requests are accepted.
actor FakeTransport: CaptureTransport {
    enum Reply: Sendable {
        case http(Int, String, contentType: String = "application/json")
        case failure(URLError.Code)
        /// The server accepted it but the reply never arrived.
        case acceptedThenLost
    }

    private var script: [Reply]
    private(set) var requests: [URLRequest] = []
    private(set) var bodies: [Data] = []
    private var hook: (@Sendable (Int) async -> Void)?

    init(_ script: [Reply] = []) { self.script = script }

    func setHook(_ hook: @escaping @Sendable (Int) async -> Void) { self.hook = hook }

    func send(_ request: URLRequest, bodyFile: URL) async throws -> (Data, HTTPURLResponse) {
        let body = try Data(contentsOf: bodyFile)
        requests.append(request)
        bodies.append(body)
        let number = requests.count
        let reply = script.isEmpty ? Reply.http(202, accepted(number)) : script.removeFirst()
        if let hook { await hook(number) }
        switch reply {
        case .http(let code, let body, let contentType):
            return (Data(body.utf8), response(code, contentType))
        case .failure(let code):
            throw URLError(code)
        case .acceptedThenLost:
            throw URLError(.networkConnectionLost)
        }
    }

    func forms() -> [ParsedForm] {
        zip(requests, bodies).compactMap { ParsedForm.parse($1, contentType: $0.value(forHTTPHeaderField: "Content-Type") ?? "") }
    }

    func texts() -> [String] { forms().compactMap { $0.field("text") } }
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

actor SleepLog {
    private(set) var delays: [TimeInterval] = []
    func record(_ delay: TimeInterval) { delays.append(delay) }
}

struct NotEnrolled: CaptureCredentialProvider {
    func headers() async throws -> [String: String] { throw CaptureError.notEnrolled }
}

func makeQueue(_ dir: TempDir, _ transport: FakeTransport,
               credentials: any CaptureCredentialProvider = StaticCredentials(testHeaders),
               device: CaptureDevice = testDevice, clientLabel: String = "ios/1.0 (12)",
               sleeps: SleepLog = SleepLog(), now: Date = baseDate) -> CaptureQueue {
    CaptureQueue(
        directory: dir.url,
        client: CaptureClient(endpoint: testEndpoint, credentials: credentials, transport: transport),
        device: device, clientLabel: clientLabel,
        sleep: { await sleeps.record($0) },
        now: { now })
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
