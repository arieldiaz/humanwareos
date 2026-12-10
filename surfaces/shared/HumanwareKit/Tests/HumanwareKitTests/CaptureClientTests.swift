import Foundation
import Testing
@testable import HumanwareKit

private func record(_ payload: CapturePayload, note: String? = nil, payloadFile: String? = nil,
                    location: CaptureLocation? = nil, context: String? = nil) -> QueuedCapture {
    QueuedCapture(id: UUID(), sequenceKey: "000000000000001-x", capturedAt: "2026-11-06T16:03:12.345Z",
                  device: testDevice, client: "ios/1.0 (12)", payload: payload, note: note,
                  payloadFile: payloadFile, context: context, location: location, recording: nil)
}

@Suite struct CaptureFormTests {
    @Test func fileFormRoundTripsEveryField() throws {
        let bytes = Data([0xFF, 0xD8, 0x0D, 0x0A, 0x2D, 0x2D, 0x00, 0xFF])
        let name = #"Café "summit" \ notes\#r\#n.jpg"#
        let item = record(.file(fileName: name), note: "for the trip", payloadFile: "x.payload",
                          location: CaptureLocation(latitude: 40.7128, longitude: -74.006, city: "Example City",
                                                    state: "EX", name: "Example Park"),
                          context: "works")
        let (form, body) = try formBody(item, payload: bytes)
        let parsed = try #require(ParsedForm.parse(body, contentType: form.contentType))

        #expect(parsed.field("deviceName") == "Test iPhone")
        #expect(parsed.field("deviceModel") == "iPhone")
        #expect(parsed.field("capturedAt") == "2026-11-06T16:03:12.345Z")
        #expect(parsed.field("client") == "ios/1.0 (12)")
        #expect(parsed.field("context") == "works")
        #expect(parsed.field("latitude") == "40.7128")
        #expect(parsed.field("longitude") == "-74.006")
        #expect(parsed.field("locationCity") == "Example City")
        #expect(parsed.field("locationState") == "EX")
        #expect(parsed.field("locationName") == "Example Park")
        #expect(parsed.field("note") == "for the trip")
        let file = try #require(parsed.file("file"))
        #expect(file.data == bytes)
        #expect(file.fileName == #"Café "summit" \ notes.jpg"#)
        #expect(file.contentType == "image/jpeg")
        #expect(body.range(of: Data("notes\r\n".utf8)) == nil)
    }

    @Test func nilFieldsAreOmittedAndPrimaryPartsMatchKind() throws {
        func parse(_ item: QueuedCapture, _ payload: Data? = nil) throws -> ParsedForm {
            let (form, body) = try formBody(item, payload: payload)
            return try #require(ParsedForm.parse(body, contentType: form.contentType))
        }
        let dictation = try parse(record(.dictation("buy milk ✓")))
        #expect(dictation.parts.map(\.name) == ["deviceName", "deviceModel", "capturedAt", "client", "text"])
        #expect(dictation.field("text") == "buy milk ✓")

        let note = try parse(record(.note("just a note"), note: "ignored"))
        #expect(note.fields("note") == ["just a note"])

        let link = try parse(record(.link(URL(string: "https://example.com/a?b=c")!), note: "read later"))
        #expect(link.field("url") == "https://example.com/a?b=c")
        #expect(link.field("note") == "read later")

        let audio = try parse(record(.audio(fileName: "memo.m4a"), payloadFile: "x.payload"), Data("abc".utf8))
        #expect(audio.file("audio")?.contentType == "audio/mp4")
        #expect(audio.file("audio")?.data == Data("abc".utf8))
        #expect(audio.field("context") == nil && audio.field("latitude") == nil)
    }

    @Test func mimeTypeFallsBack() {
        #expect(CaptureForm.mimeType(forFileName: "scan.PDF") == "application/pdf")
        #expect(CaptureForm.mimeType(forFileName: "photo.heic") == "image/heic")
        #expect(CaptureForm.mimeType(forFileName: "mystery") == "application/octet-stream")
    }
}

struct OutcomeCase: Sendable, CustomTestStringConvertible {
    enum Expect: Sendable, Equatable { case delivered(duplicate: Bool), rejected(String), unauthorized, retry }
    let label: String
    let result: UploadResult
    let expect: Expect
    var testDescription: String { label }

    static func http(_ code: Int, _ body: String, contentType: String = "application/json") -> UploadResult {
        .response(status: code, contentType: contentType, body: Data(body.utf8))
    }
}

@Suite struct CaptureClientTests {
    static let cases: [OutcomeCase] = [
        .init(label: "202 accepted", result: OutcomeCase.http(202, accepted(1)), expect: .delivered(duplicate: false)),
        .init(label: "200 duplicate", result: OutcomeCase.http(200, duplicateBody), expect: .delivered(duplicate: true)),
        .init(label: "400 json", result: OutcomeCase.http(400, #"{"error":"invalidField","message":"Missing deviceName"}"#), expect: .rejected("invalidField")),
        .init(label: "413 json", result: OutcomeCase.http(413, #"{"error":"tooLarge","message":"Too big"}"#), expect: .rejected("tooLarge")),
        .init(label: "415 json", result: OutcomeCase.http(415, #"{"error":"unsupportedType"}"#), expect: .rejected("unsupportedType")),
        .init(label: "401", result: OutcomeCase.http(401, ""), expect: .unauthorized),
        .init(label: "403 html", result: OutcomeCase.http(403, "<html>Forbidden</html>", contentType: "text/html"), expect: .unauthorized),
        .init(label: "302", result: OutcomeCase.http(302, "", contentType: "text/plain"), expect: .unauthorized),
        .init(label: "200 html login page", result: OutcomeCase.http(200, "\n <!DOCTYPE html><html>Sign in</html>", contentType: "text/plain"), expect: .unauthorized),
        .init(label: "200 login page reached by a followed redirect", result: .response(status: 200, contentType: "text/html; charset=utf-8", body: Data()), expect: .unauthorized),
        .init(label: "202 json with the body lost", result: OutcomeCase.http(202, ""), expect: .delivered(duplicate: false)),
        .init(label: "200 json with the body lost", result: OutcomeCase.http(200, ""), expect: .delivered(duplicate: true)),
        .init(label: "202 with no body and no content type", result: .response(status: 202, contentType: nil, body: Data()), expect: .retry),
        .init(label: "204 json with no body", result: OutcomeCase.http(204, ""), expect: .retry),
        .init(label: "408", result: OutcomeCase.http(408, ""), expect: .retry),
        .init(label: "429", result: OutcomeCase.http(429, ""), expect: .retry),
        .init(label: "500", result: OutcomeCase.http(500, "oops", contentType: "text/plain"), expect: .retry),
        .init(label: "503", result: OutcomeCase.http(503, #"{"error":"unavailable"}"#), expect: .retry),
        .init(label: "network failure", result: .failed(URLError(.notConnectedToInternet).localizedDescription), expect: .retry),
        .init(label: "2xx garbage", result: OutcomeCase.http(202, "garbage"), expect: .retry),
        .init(label: "2xx unknown status", result: OutcomeCase.http(200, #"{"status":"maybe"}"#), expect: .retry),
    ]

    @Test(arguments: cases)
    func classifiesOutcome(_ c: OutcomeCase) {
        let actual: OutcomeCase.Expect? = switch CaptureClient.classify(c.result) {
        case .delivered(_, let duplicate, _): .delivered(duplicate: duplicate)
        case .rejected(let reason, _): .rejected(reason)
        case .unauthorized: .unauthorized
        case .retry(let message): message.isEmpty ? nil : .retry
        }
        #expect(actual == c.expect)
    }

    @Test func acceptedCarriesServiceFields() {
        #expect(CaptureClient.classify(OutcomeCase.http(202, accepted(7)))
                == .delivered(captureId: "cap-7", duplicate: false, message: "Sent ✓"))
    }

    @Test func requestCarriesCredentialHeadersAndMultipartFromAFile() async throws {
        let dir = TempDir(); defer { dir.cleanup() }
        try FileManager.default.createDirectory(at: dir.url, withIntermediateDirectories: true)
        let client = CaptureClient(endpoint: testEndpoint, credentials: StaticCredentials(testHeaders))
        guard case .success(let headers) = await client.headers() else { Issue.record("no headers"); return }
        let body = dir.url.appendingPathComponent("body")
        let request = try client.prepare(record(.note("hi")), payloadFile: nil, headers: headers, body: body)
        #expect(request.httpMethod == "POST")
        #expect(request.url == testEndpoint)
        #expect(request.httpBody == nil && request.httpBodyStream == nil)
        #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Id") == "test-id")
        #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Secret") == "test-secret")
        let contentType = try #require(request.value(forHTTPHeaderField: "Content-Type"))
        #expect(contentType.hasPrefix("multipart/form-data; boundary="))
        #expect(ParsedForm.parse(try Data(contentsOf: body), contentType: contentType)?.field("note") == "hi")
    }

    @Test func notEnrolledIsUnauthorizedWithoutSending() async {
        for credentials in [NotEnrolled(), StaticCredentials([:])] as [any CaptureCredentialProvider] {
            guard case .failure(let failure) = await CaptureClient(endpoint: testEndpoint, credentials: credentials).headers() else {
                Issue.record("headers without a credential"); continue
            }
            #expect(failure.outcome == .unauthorized)
        }
    }
}

@Suite struct RetryPolicyTests {
    @Test func growsAndCaps() {
        let policy = RetryPolicy()
        #expect(policy.delay(attempt: 1, random: 0.5) == 2)
        #expect(policy.delay(attempt: 2, random: 0.5) == 4)
        #expect(policy.delay(attempt: 3, random: 0.5) == 8)
        #expect(policy.delay(attempt: 0, random: 0.5) == 2)
        #expect(policy.delay(attempt: 20, random: 0.5) == 900)
        #expect(policy.delay(attempt: 10_000, random: 1) == 900)
    }

    @Test func jitterStaysWithinBounds() {
        let policy = RetryPolicy()
        #expect(policy.delay(attempt: 1, random: 0) == 1.6)
        #expect(abs(policy.delay(attempt: 1, random: 1) - 2.4) < 1e-9)
        #expect(policy.delay(attempt: 1, random: -5) == 1.6)
        for step in 0...100 {
            let random = Double(step) / 100
            for attempt in 1...15 {
                let raw = min(900, 2 * pow(2, Double(attempt - 1)))
                let delay = policy.delay(attempt: attempt, random: random)
                #expect(delay >= raw * 0.8 - 1e-9 && delay <= min(900, raw * 1.2) + 1e-9)
            }
        }
    }
}
