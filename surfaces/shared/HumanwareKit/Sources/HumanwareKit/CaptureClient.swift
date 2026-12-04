import Foundation

/// Supplies the request headers that authenticate this device (in production
/// the Cloudflare Access service-token pair). Throws `CaptureError.notEnrolled`
/// when the device has no credential.
public protocol CaptureCredentialProvider: Sendable {
    func headers() async throws -> [String: String]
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

/// Sends one HTTP request whose body is a file, so a long recording is never
/// held in memory. Swapped for a fake in tests.
public protocol CaptureTransport: Sendable {
    func send(_ request: URLRequest, bodyFile: URL) async throws -> (Data, HTTPURLResponse)
}

/// The production transport. Redirects are not followed: a redirect from the
/// edge means the credential was refused, and following it would only fetch a
/// login page.
public struct URLSessionTransport: CaptureTransport {
    public let session: URLSession
    public init(session: URLSession = .shared) { self.session = session }

    public func send(_ request: URLRequest, bodyFile: URL) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.upload(for: request, fromFile: bodyFile, delegate: NoRedirect())
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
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

/// Delivers queued captures to the capture endpoint and classifies the result.
public struct CaptureClient: Sendable {
    public let endpoint: URL
    let credentials: any CaptureCredentialProvider
    let transport: any CaptureTransport

    public init(endpoint: URL, credentials: any CaptureCredentialProvider,
                transport: any CaptureTransport = URLSessionTransport()) {
        self.endpoint = endpoint
        self.credentials = credentials
        self.transport = transport
    }

    /// Sends one capture. The multipart body is streamed from `payloadFile`
    /// into a temporary file, uploaded, and removed.
    public func deliver(_ item: QueuedCapture, payloadFile: URL?) async -> DeliveryOutcome {
        let headers: [String: String]
        do {
            headers = try await credentials.headers()
        } catch CaptureError.notEnrolled {
            return .unauthorized
        } catch {
            return .retry("Credential unavailable: \(error.localizedDescription)")
        }

        let form = CaptureForm(item)
        let body = FileManager.default.temporaryDirectory
            .appendingPathComponent("capture-body-\(UUID().uuidString)", isDirectory: false)
        defer { try? FileManager.default.removeItem(at: body) }
        do {
            try form.write(payloadFile: payloadFile, to: body)
        } catch {
            return .retry("Could not read the capture: \(error.localizedDescription)") // e.g. protected data unavailable
        }
        var request = URLRequest(url: endpoint, timeoutInterval: 120)
        request.httpMethod = "POST"
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await transport.send(request, bodyFile: body)
            return Self.classify(data, response)
        } catch {
            return .retry(error.localizedDescription)
        }
    }

    private struct Reply: Decodable {
        var status: String?
        var captureId: String?
        var message: String?
        var error: String?
    }

    static func classify(_ data: Data, _ response: HTTPURLResponse) -> DeliveryOutcome {
        let code = response.statusCode
        let reply = try? JSONDecoder().decode(Reply.self, from: data)
        switch code {
        case 200..<300:
            if let reply, let status = reply.status, status == "accepted" || status == "duplicate" {
                return .delivered(captureId: reply.captureId, duplicate: status == "duplicate", message: reply.message)
            }
            // A 2xx HTML page is the edge's login page reached some other way.
            return isHTML(data, response) ? .unauthorized : .retry("Unexpected response (HTTP \(code))")
        case 300..<400, 401, 403:
            return .unauthorized
        case 400, 413, 415:
            return .rejected(reason: reply?.error ?? "http-\(code)", message: reply?.message)
        default: // 408, 429, 5xx, and anything unexpected
            return .retry(reply?.message ?? reply?.error.map { "\($0) (HTTP \(code))" } ?? "HTTP \(code)")
        }
    }

    private static func isHTML(_ data: Data, _ response: HTTPURLResponse) -> Bool {
        if response.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("html") == true { return true }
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
