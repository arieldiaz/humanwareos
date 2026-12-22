import CryptoKit
import Foundation
import Testing
@testable import HumanwareKit

/// `services/voice-intake/device-signature.fixture.json`: a capture request and a
/// pairing proof this kit signed, which the service's tests verify with Node.
private let fixtureURL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("services/voice-intake/device-signature.fixture.json")

private let ticket = "fixture-ticket-0123456789abcdefghijklmnopqr"
private let deviceId = "0123456789abcdef0123456789abcdef"
private let fixtureDevice = CaptureDevice(name: "Test Mac", model: "Mac15,3")
private let endpoint = URL(string: "https://intake.example.test/device/capture")!

private func fixtureRecord() -> QueuedCapture {
    QueuedCapture(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, sequenceKey: "000000000000001-fixture",
                  capturedAt: "2026-11-06T15:00:00.000Z", device: fixtureDevice, client: "macos/0.3.0 (15)",
                  payload: .note("Fixture note: call the vet."), note: nil, payloadFile: nil, context: nil, location: nil, recording: nil)
}

/// Builds the signed request exactly as the queue does, with a fixed boundary.
private func signedRequest(key: DeviceKey) throws -> (URLRequest, Data) {
    let paired = PairedDevice(deviceId: deviceId, captureURL: endpoint, pairedWith: "os.example.test", name: fixtureDevice.name, key: key)
    let client = CaptureClient(endpoint: endpoint, credentials: PairedCredentials(store: MemoryPairingStore(paired)))
    let body = FileManager.default.temporaryDirectory.appendingPathComponent("pairing-\(UUID().uuidString).body")
    defer { try? FileManager.default.removeItem(at: body) }
    var request = try client.prepare(fixtureRecord(), payloadFile: nil, headers: [:], body: body)
    // prepare picks a random boundary; rebuild the body and signature with a fixed one so the fixture is stable to read.
    let form = CaptureForm(fixtureRecord(), boundary: "HumanwareKit-FIXTURE")
    try form.write(payloadFile: nil, to: body)
    request.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
    try PairedCredentials(store: MemoryPairingStore(paired)).sign(&request, bodyFile: body)
    return (request, try Data(contentsOf: body))
}

private func verify(_ signature: String?, _ message: String?, publicKey: String) throws -> Bool {
    guard let signature, let message, let der = Data(base64Encoded: publicKey), let raw = Data(base64Encoded: signature) else { return false }
    return try P256.Signing.PublicKey(derRepresentation: der).isValidSignature(try P256.Signing.ECDSASignature(derRepresentation: raw), for: Data(message.utf8))
}

@Suite struct DeviceSignatureTests {
    @Test func signedRequestCarriesDeviceDigestAndAVerifiableSignature() throws {
        let key = try DeviceKey.generate(secureEnclave: false)
        let (request, body) = try signedRequest(key: key)
        let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        #expect(request.value(forHTTPHeaderField: DeviceSignature.deviceHeader) == deviceId)
        #expect(request.value(forHTTPHeaderField: DeviceSignature.digestHeader) == digest)
        let canonical = DeviceSignature.canonical(method: "POST", path: "/device/capture", deviceId: deviceId,
                                                  contentType: "multipart/form-data; boundary=HumanwareKit-FIXTURE", digest: digest)
        #expect(canonical.components(separatedBy: "\n").count == 6, "the body's length is not signed")
        #expect(try verify(request.value(forHTTPHeaderField: DeviceSignature.signatureHeader), canonical, publicKey: try key.publicKey()))
        #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Id") == nil)
    }

    @Test func aSecureEnclaveKeySignsWhereThereIsOne() throws {
        guard SecureEnclave.isAvailable else { return }
        let key = try DeviceKey.generate()
        #expect(key.kind == .secureEnclave)
        #expect(try verify(try key.sign("hello").base64EncodedString(), "hello", publicKey: try key.publicKey()))
        let reloaded = try JSONDecoder().decode(DeviceKey.self, from: try JSONEncoder().encode(key))
        #expect(try reloaded.publicKey() == (try key.publicKey()))
    }

    @Test func anUnpairedDeviceSendsNothing() async throws {
        let client = CaptureClient(endpoint: endpoint, credentials: PairedCredentials(store: MemoryPairingStore()))
        guard case .failure(let failure) = await client.headers() else { Issue.record("expected not enrolled"); return }
        #expect(failure.outcome == .unauthorized)
    }

    /// The service's tests verify this file; this one checks it still matches what the kit builds.
    @Test func committedFixtureMatchesTheKit() throws {
        let fixture = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: fixtureURL)) as? [String: Any])
        let headers = try #require(fixture["headers"] as? [String: String])
        let publicKey = try #require(fixture["publicKey"] as? String)
        let encoded = try #require(fixture["body"] as? String)
        let body = try #require(Data(base64Encoded: encoded))
        let fixed = CaptureForm(fixtureRecord(), boundary: "HumanwareKit-FIXTURE")
        let rebuilt = FileManager.default.temporaryDirectory.appendingPathComponent("fixture-\(UUID().uuidString).body")
        defer { try? FileManager.default.removeItem(at: rebuilt) }
        try fixed.write(payloadFile: nil, to: rebuilt)
        #expect(try Data(contentsOf: rebuilt) == body, "the kit still writes the fixture's body")
        let digest = try DeviceSignature.digest(of: rebuilt)
        let canonical = DeviceSignature.canonical(method: "POST", path: DeviceSignature.capturePath, deviceId: deviceId,
                                                  contentType: fixed.contentType, digest: digest)
        #expect(canonical == fixture["canonical"] as? String)
        #expect(headers[DeviceSignature.digestHeader] == digest)
        #expect(try verify(headers[DeviceSignature.signatureHeader], canonical, publicKey: publicKey))
        let pairing = try #require(fixture["pairing"] as? [String: String])
        #expect(pairing["canonical"] == DeviceSignature.canonicalPairing(ticket: ticket, publicKey: publicKey))
        #expect(try verify(pairing["proof"], pairing["canonical"], publicKey: publicKey))
    }

    /// Writes the fixture from a fresh throwaway key:
    /// `HUMANWARE_WRITE_SIGNING_FIXTURE=1 surfaces/shared/swift-test.sh surfaces/shared/HumanwareKit --filter writeFixture`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["HUMANWARE_WRITE_SIGNING_FIXTURE"] != nil))
    func writeFixture() throws {
        let key = try DeviceKey.generate(secureEnclave: false)
        let publicKey = try key.publicKey()
        let (request, body) = try signedRequest(key: key)
        let pairing = DeviceSignature.canonicalPairing(ticket: ticket, publicKey: publicKey)
        let digest = try #require(request.value(forHTTPHeaderField: DeviceSignature.digestHeader))
        let contentType = try #require(request.value(forHTTPHeaderField: "Content-Type"))
        let fixture: [String: Any] = [
            "about": "A throwaway key's public half, and a capture and pairing proof HumanwareKit signed with it. Written by DevicePairingTests.writeFixture; verified by devices.test.mjs.",
            "deviceId": deviceId, "publicKey": publicKey,
            "canonical": DeviceSignature.canonical(method: "POST", path: DeviceSignature.capturePath, deviceId: deviceId,
                                                   contentType: contentType, digest: digest),
            "headers": [String: String](uniqueKeysWithValues: ["Content-Type", DeviceSignature.deviceHeader, DeviceSignature.digestHeader, DeviceSignature.signatureHeader]
                .map { ($0, request.value(forHTTPHeaderField: $0) ?? "") }),
            "body": body.base64EncodedString(),
            "pairing": ["ticket": ticket, "canonical": pairing, "proof": try key.sign(pairing).base64EncodedString()],
        ]
        try JSONSerialization.data(withJSONObject: fixture, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]).write(to: fixtureURL)
    }
}

/// A fake service answer for `Pairing.pair`.
private func answer(_ status: Int, _ body: [String: String], url: URL? = nil, sent: Box<URLRequest>? = nil) -> PairingTransport {
    { request in
        sent?.value = request
        let data = try JSONSerialization.data(withJSONObject: body)
        return (data, HTTPURLResponse(url: url ?? request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!)
    }
}

private final class Box<T>: @unchecked Sendable { var value: T?; init() {} }

@Suite struct PairingTests {
    private static let capture = "capture=https%3A%2F%2Fintake.example.test%2Fdevice%2Fcapture"
    private let link = try! PairingLink.parse(URL(string: "humanwareos-mac://pair?url=https%3A%2F%2Fos.example.test%2Fvoice-intake%2Fdevices%2Fpair&\(Self.capture)&ticket=\(ticket)")!)

    @Test func linkIsReadOnlyForHTTPSAndAWellFormedTicket() throws {
        #expect(link.endpoint.absoluteString == "https://os.example.test/voice-intake/devices/pair")
        #expect(link.captureURL == endpoint)
        #expect(link.origin == "os.example.test" && link.captureHost == "intake.example.test")
        #expect(link.ticket == ticket)
        let port = try PairingLink.parse(URL(string: "humanwareos-mac://pair?url=https://os.example.test:8443/p&\(Self.capture)&ticket=\(ticket)")!)
        #expect(port.origin == "os.example.test:8443")
        let cases: [(String, PairingLink.Failure)] = [
            ("humanwareos-mac://pair?url=http://os.example.test/p&\(Self.capture)&ticket=\(ticket)", .notHTTPS),
            ("humanwareos-mac://pair?url=https://user:pw@os.example.test/p&\(Self.capture)&ticket=\(ticket)", .notHTTPS),
            ("humanwareos-mac://pair?url=javascript:alert(1)&\(Self.capture)&ticket=\(ticket)", .notHTTPS),
            ("humanwareos-mac://pair?url=https:///p&\(Self.capture)&ticket=\(ticket)", .notHTTPS),
            ("humanwareos-mac://pair?url=https://os.example.test/p&capture=http://intake.example.test/c&ticket=\(ticket)", .notHTTPS),
            ("humanwareos-mac://pair?url=https://os.example.test/p&\(Self.capture)&ticket=short", .unreadable),
            ("humanwareos-mac://pair?url=https://os.example.test/p&ticket=\(ticket)", .unreadable),
            ("humanwareos-mac://pair?url=https://os.example.test/p&\(Self.capture)", .unreadable),
            ("humanwareos-mac://other?url=https://os.example.test/p&\(Self.capture)&ticket=\(ticket)", .unreadable),
        ]
        for (text, failure) in cases {
            #expect(throws: failure, "\(text)") { try PairingLink.parse(URL(string: text)!) }
        }
    }

    /// The host is checked as written, before percent-decoding: nothing but ASCII letters, digits, dots and hyphens.
    @Test func aHostWithAnythingButLettersDigitsDotsAndHyphensIsRefused() throws {
        // Each pairing address appears in the link percent-encoded once more, as the page writes it.
        let hosts = ["os%2Eexample.test", "os.exa%0Ample.test", "os.exa%E2%80%AEmple.test", "os_example.test", "os.ex%20ample.test", "exämple.test"]
        for host in hosts {
            let address = "https://\(host)/p".addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
            let text = "humanwareos-mac://pair?url=\(address)&\(Self.capture)&ticket=\(ticket)"
            guard let url = URL(string: text) else { continue }
            #expect(throws: (any Error).self, "\(host)") { try PairingLink.parse(url) }
            #expect((try? PairingLink.parse(url)) == nil)
        }
        let encodedCapture = "https://intake%2Eexample.test/c".addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        #expect(throws: PairingLink.Failure.invalidHost) {
            try PairingLink.parse(URL(string: "humanwareos-mac://pair?url=https://os.example.test/p&capture=\(encodedCapture)&ticket=\(ticket)")!)
        }
        #expect(throws: PairingLink.Failure.invalidHost) {
            try PairingLink.parse(URL(string: "humanwareos-mac://pair?url=https%3A%2F%2Fos%252Eexample.test%2Fp&\(Self.capture)&ticket=\(ticket)")!)
        }
        #expect(try PairingLink.parse(URL(string: "humanwareos-mac://pair?url=https://xn--exmple-cua.test/p&\(Self.capture)&ticket=\(ticket)")!).origin == "xn--exmple-cua.test")
    }

    @Test func pairingSendsOnlyThePublicKeyAndAProofAndReturnsThePairing() async throws {
        let key = try DeviceKey.generate(secureEnclave: false)
        let sent = Box<URLRequest>()
        let paired = try await Pairing.pair(link, device: fixtureDevice, key: key,
                                            transport: answer(201, ["deviceId": deviceId, "captureUrl": "https://intake.example.test/device/capture"], sent: sent))
        #expect(paired == PairedDevice(deviceId: deviceId, captureURL: endpoint, pairedWith: "os.example.test", name: "Test Mac", key: key))
        #expect(paired.captureHost == "intake.example.test")
        let request = try #require(sent.value)
        #expect(request.httpMethod == "POST")
        #expect(request.url == link.endpoint)
        let sentBody = try #require(request.httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: sentBody) as? [String: String])
        #expect(Set(body.keys) == ["ticket", "publicKey", "proof", "name", "model"])
        #expect(body["publicKey"] == (try key.publicKey()))
        #expect(try verify(body["proof"], DeviceSignature.canonicalPairing(ticket: ticket, publicKey: try key.publicKey()), publicKey: try key.publicKey()))
    }

    @Test func refusalsAndOddAnswersAreNotPairings() async throws {
        let key = try DeviceKey.generate(secureEnclave: false)
        await #expect(throws: PairingError.ticketRefused) {
            try await Pairing.pair(link, device: fixtureDevice, key: key, transport: answer(403, ["error": "invalid_ticket"]))
        }
        await #expect(throws: PairingError.refused("pairing_not_configured")) {
            try await Pairing.pair(link, device: fixtureDevice, key: key, transport: answer(503, ["error": "pairing_not_configured"]))
        }
        await #expect(throws: PairingError.unconfirmed, "the service could not tell the owner") {
            try await Pairing.pair(link, device: fixtureDevice, key: key, transport: answer(503, ["error": "pairing_unconfirmed"]))
        }
        await #expect(throws: PairingError.invalidResponse, "a capture address other than the one the owner confirmed") {
            try await Pairing.pair(link, device: fixtureDevice, key: key, transport: answer(201, ["deviceId": deviceId, "captureUrl": "https://elsewhere.example.test/device/capture"]))
        }
        await #expect(throws: PairingError.invalidResponse, "a capture address that is not https") {
            try await Pairing.pair(link, device: fixtureDevice, key: key, transport: answer(201, ["deviceId": deviceId, "captureUrl": "http://intake.example.test/device/capture"]))
        }
        await #expect(throws: PairingError.invalidResponse, "an answer from another address") {
            try await Pairing.pair(link, device: fixtureDevice, key: key, transport: answer(201, ["deviceId": deviceId, "captureUrl": "https://intake.example.test/device/capture"],
                                                                                         url: URL(string: "https://elsewhere.example.test/pair")!))
        }
        await #expect(throws: PairingError.invalidResponse) {
            try await Pairing.pair(link, device: fixtureDevice, key: key, transport: answer(201, ["deviceId": "nope", "captureUrl": "https://intake.example.test/device/capture"]))
        }
    }
}
