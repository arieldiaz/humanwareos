import Foundation

/// Supplies what authenticates this device: fixed headers (the Cloudflare
/// Access service-token pair) or, for a paired device, a signature over each
/// request's body (`PairedCredentials`). Throws `CaptureError.notEnrolled`
/// when the device has no credential.
public protocol CaptureCredentialProvider: Sendable {
    func headers() async throws -> [String: String]
    /// Called once the body file is written, to sign the finished request. Fixed headers need nothing.
    func sign(_ request: inout URLRequest, bodyFile: URL) throws
}

extension CaptureCredentialProvider {
    public func sign(_ request: inout URLRequest, bodyFile: URL) throws {}
}

/// Fixed headers, for the Mac app and tests. Empty headers mean not enrolled.
public struct StaticCredentials: CaptureCredentialProvider {
    public let values: [String: String]
    public init(_ values: [String: String]) { self.values = values }
    public func headers() async throws -> [String: String] {
        guard !values.isEmpty else { throw CaptureError.notEnrolled }
        return values
    }
}

/// How one delivery attempt ended, as the queue needs to act on it.
public enum DeliveryOutcome: Sendable, Equatable {
    /// Accepted now or earlier (`duplicate`): the record is marked delivered.
    case delivered(captureId: String?, duplicate: Bool, message: String?)
    /// The service will never accept this capture (400, 413, 415).
    case rejected(reason: String, message: String?)
    /// The credential is missing, wrong, or revoked; retrying will not help.
    case unauthorized
    /// A transient failure; try again later.
    case retry(String)
}

/// Builds the request for a queued capture and reads the service's answer.
/// The upload itself is the system's (`UploadSession`); this type never
/// touches the network, so the same classification serves every path.
public struct CaptureClient: Sendable {
    public let endpoint: URL
    let credentials: any CaptureCredentialProvider

    public init(endpoint: URL, credentials: any CaptureCredentialProvider) {
        self.endpoint = endpoint
        self.credentials = credentials
    }

    /// This device's credential headers, or the outcome that applies without
    /// sending: `.unauthorized` when not enrolled, `.retry` when the credential
    /// cannot be read now (for example the Keychain before first unlock).
    func headers() async -> Result<[String: String], Failure> {
        do {
            return .success(try await credentials.headers())
        } catch CaptureError.notEnrolled {
            return .failure(Failure(outcome: .unauthorized))
        } catch {
            return .failure(Failure(outcome: .retry("Credential unavailable: \(error.localizedDescription)")))
        }
    }

    struct Failure: Error { let outcome: DeliveryOutcome }

    /// Writes the multipart body for `item` to `body`, streaming the payload
    /// from its file, and returns the request that uploads it, signed when the
    /// credential signs. Only the boundary differs between attempts.
    func prepare(_ item: QueuedCapture, payloadFile: URL?, headers: [String: String], body: URL) throws -> URLRequest {
        let form = CaptureForm(item)
        try form.write(payloadFile: payloadFile, to: body)
        var request = URLRequest(url: endpoint, timeoutInterval: 120)
        request.httpMethod = "POST"
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        try credentials.sign(&request, bodyFile: body)
        return request
    }

    private struct Reply: Decodable {
        var status: String?
        var captureId: String?
        var message: String?
        var error: String?
    }

    /// How an upload ended, as the queue acts on it.
    public static func classify(_ result: UploadResult) -> DeliveryOutcome {
        let code: Int, contentType: String?, data: Data
        switch result {
        case .failed(let message): return .retry(message)
        case .response(let status, let type, let body): (code, contentType, data) = (status, type, body)
        }
        let reply = try? JSONDecoder().decode(Reply.self, from: data)
        switch code {
        case 200..<300:
            if let reply, let status = reply.status, status == "accepted" || status == "duplicate" {
                return .delivered(captureId: reply.captureId, duplicate: status == "duplicate", message: reply.message)
            }
            // A 2xx HTML page is the edge's login page: a background session follows redirects itself.
            if isHTML(data, contentType) { return .unauthorized }
            // The service answers 202 (accepted) or 200 (duplicate) in JSON only after it has stored the
            // capture. If the system hands back that answer without its body (a task that finished while
            // no process held the session), the status is the receipt; uploading the recording again
            // every few minutes would not make it more delivered.
            if data.isEmpty, code == 200 || code == 202, contentType?.lowercased().contains("json") == true {
                return .delivered(captureId: nil, duplicate: code == 200, message: nil)
            }
            return .retry("Unexpected response (HTTP \(code))")
        case 300..<400, 401, 403:
            return .unauthorized
        case 400, 413, 415:
            return .rejected(reason: reply?.error ?? "http-\(code)", message: reply?.message)
        default: // 408, 429, 5xx, and anything unexpected
            return .retry(reply?.message ?? reply?.error.map { "\($0) (HTTP \(code))" } ?? "HTTP \(code)")
        }
    }

    private static func isHTML(_ data: Data, _ contentType: String?) -> Bool {
        if contentType?.lowercased().contains("html") == true { return true }
        return data.first(where: { ![0x20, 0x09, 0x0A, 0x0D].contains($0) }) == UInt8(ascii: "<")
    }
}

/// Exponential backoff with jitter. Pure: the caller supplies `random` in 0...1.
public struct RetryPolicy: Sendable, Equatable {
    public var base: TimeInterval
    public var factor: Double
    public var maximum: TimeInterval
    /// Fraction of the delay added or removed at random (0.2 means ±20 %).
    public var jitter: Double

    public init(base: TimeInterval = 2, factor: Double = 2, maximum: TimeInterval = 15 * 60, jitter: Double = 0.2) {
        self.base = base
        self.factor = factor
        self.maximum = maximum
        self.jitter = jitter
    }

    /// Delay before retrying an item that has failed `attempt` times (1-based).
    public func delay(attempt: Int, random: Double) -> TimeInterval {
        let raw = min(maximum, base * pow(factor, Double(max(attempt, 1) - 1)))
        let spread = jitter * (2 * min(max(random, 0), 1) - 1)
        return min(maximum, max(0, raw * (1 + spread)))
    }
}
