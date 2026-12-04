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
    let reply: FakeTransport.Reply
    let expect: Expect
    var testDescription: String { label }
}

@Suite struct CaptureClientTests {
    static let cases: [OutcomeCase] = [
        .init(label: "202 accepted", reply: .http(202, accepted(1)), expect: .delivered(duplicate: false)),
        .init(label: "200 duplicate", reply: .http(200, duplicateBody), expect: .delivered(duplicate: true)),
        .init(label: "400 json", reply: .http(400, #"{"error":"invalidField","message":"Missing deviceName"}"#), expect: .rejected("invalidField")),
        .init(label: "413 json", reply: .http(413, #"{"error":"tooLarge","message":"Too big"}"#), expect: .rejected("tooLarge")),
        .init(label: "415 json", reply: .http(415, #"{"error":"unsupportedType"}"#), expect: .rejected("unsupportedType")),
        .init(label: "401", reply: .http(401, ""), expect: .unauthorized),
        .init(label: "403 html", reply: .http(403, "<html>Forbidden</html>", contentType: "text/html"), expect: .unauthorized),
        .init(label: "302", reply: .http(302, "", contentType: "text/plain"), expect: .unauthorized),
        .init(label: "200 html login page", reply: .http(200, "\n <!DOCTYPE html><html>Sign in</html>", contentType: "text/plain"), expect: .unauthorized),
        .init(label: "408", reply: .http(408, ""), expect: .retry),
        .init(label: "429", reply: .http(429, ""), expect: .retry),
        .init(label: "500", reply: .http(500, "oops", contentType: "text/plain"), expect: .retry),
        .init(label: "503", reply: .http(503, #"{"error":"unavailable"}"#), expect: .retry),
        .init(label: "URLError", reply: .failure(.notConnectedToInternet), expect: .retry),
        .init(label: "2xx garbage", reply: .http(202, "garbage"), expect: .retry),
        .init(label: "2xx unknown status", reply: .http(200, #"{"status":"maybe"}"#), expect: .retry),
    ]

    @Test(arguments: cases)
    func classifiesOutcome(_ c: OutcomeCase) async {
        let client = CaptureClient(endpoint: testEndpoint, credentials: StaticCredentials(testHeaders),
                                   transport: FakeTransport([c.reply]))
        let outcome = await client.deliver(record(.note("hello")), payloadFile: nil)
        let actual: OutcomeCase.Expect? = switch outcome {
        case .delivered(_, let duplicate, _): .delivered(duplicate: duplicate)
        case .rejected(let reason, _): .rejected(reason)
        case .unauthorized: .unauthorized
        case .retry(let message): message.isEmpty ? nil : .retry
        }
        #expect(actual == c.expect)
    }

    @Test func acceptedCarriesServiceFields() async {
        let client = CaptureClient(endpoint: testEndpoint, credentials: StaticCredentials(testHeaders),
                                   transport: FakeTransport([.http(202, accepted(7))]))
        #expect(await client.deliver(record(.note("hi")), payloadFile: nil)
                == .delivered(captureId: "cap-7", duplicate: false, message: "Sent ✓"))
    }

    @Test func requestCarriesCredentialHeadersAndMultipart() async throws {
        let transport = FakeTransport()
        let client = CaptureClient(endpoint: testEndpoint, credentials: StaticCredentials(testHeaders), transport: transport)
        _ = await client.deliver(record(.note("hi")), payloadFile: nil)
        let request = try #require(await transport.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url == testEndpoint)
        #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Id") == "test-id")
        #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Secret") == "test-secret")
        #expect(request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)
    }

    @Test func notEnrolledIsUnauthorizedWithoutSending() async {
        let transport = FakeTransport()
        let client = CaptureClient(endpoint: testEndpoint, credentials: NotEnrolled(), transport: transport)
        #expect(await client.deliver(record(.note("hi")), payloadFile: nil) == .unauthorized)
        #expect(await transport.requests.isEmpty)
        #expect(await CaptureClient(endpoint: testEndpoint, credentials: StaticCredentials([:]), transport: transport)
            .deliver(record(.note("hi")), payloadFile: nil) == .unauthorized)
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
