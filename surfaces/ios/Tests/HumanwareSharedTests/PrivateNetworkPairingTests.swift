import Foundation
import HumanwareKit
import Testing
@testable import HumanwareShared

// Neutral fixtures only: example hosts, a made-up device.
private let ticket = String(repeating: "A", count: 43)
private let deviceId = "0123456789abcdef0123456789abcdef"
private let captureAddress = "https://os.example.com/voice-intake/device/capture"

private func configuration() throws -> AppConfiguration {
    try AppConfiguration(info: ["Humanware": [
        "CaptureHost": "intake.example.com", "PrivateHost": "os.example.com", "AppGroup": "group.com.example.humanware",
    ], "CFBundleShortVersionString": "1.2", "CFBundleVersion": "34"])
}

private func link(scheme: String = PrivateNetworkPairing.scheme, host: String = "os.example.com", capture: String = captureAddress, ticket: String = ticket) -> String {
    var query = URLComponents()
    query.queryItems = [URLQueryItem(name: "url", value: "https://\(host)/voice-intake/devices/pair"),
                        URLQueryItem(name: "capture", value: capture), URLQueryItem(name: "ticket", value: ticket)]
    return "\(scheme)://pair?\(query.percentEncodedQuery ?? "")"
}

/// Answers a pairing request as the service does, and notes what it was sent.
private final class Service: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var requests: [URLRequest] = []
    let status: Int
    let body: [String: Any]
    init(status: Int = 201, body: [String: Any] = ["deviceId": deviceId, "captureUrl": captureAddress]) { self.status = status; self.body = body }

    var transport: PairingTransport {
        { [self] request in
            lock.withLock { requests.append(request) }
            return (try JSONSerialization.data(withJSONObject: body),
                    HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!)
        }
    }
}

private struct FailingStore: PairingStore {
    func load() throws -> PairedDevice? { throw CocoaError(.fileReadUnknown) }
    func save(_ device: PairedDevice) throws { throw CocoaError(.fileWriteUnknown) }
    func remove() throws { throw CocoaError(.fileWriteUnknown) }
}

private func pairing(store: any PairingStore = MemoryPairingStore(), service: Service = Service()) throws -> PrivateNetworkPairing {
    try PrivateNetworkPairing(configuration: configuration(), device: CaptureDevice(name: "Test Phone", model: "iPhone"), store: store,
                              transport: service.transport, makeKey: { try DeviceKey.generate(secureEnclave: false) })
}

@Suite struct PrivateNetworkPairingTests {
    @Test func theLinkIsReadWhenItIsForThisAppAndThisBuildsPrivateHost() throws {
        let proposal = try pairing().proposal(for: "  \(link())\n")
        #expect(proposal.privateHost == "os.example.com")
        #expect(proposal.sendsTo == "os.example.com")
        #expect(proposal.title == "Pair this phone with os.example.com?")
        #expect(proposal.message.contains("will be sent to os.example.com"))
        #expect(try pairing().proposal(for: link(host: "OS.Example.COM")).privateHost == "OS.Example.COM", "the host is shown as written; only the comparison ignores case")
        // The capture host is the one the owner is told, even when it is not the private host.
        #expect(try pairing().proposal(for: link(capture: "https://intake.example.com/device/capture")).sendsTo == "intake.example.com")
    }

    @Test func aLinkForAnotherHostIsRefusedBeforeAnythingIsSent() async throws {
        let service = Service()
        let subject = try pairing(service: service)
        for host in ["evil.example.net", "os.example.com.evil.example.net", "os.example.com:8443", "xn--exmple-cua.example.com"] {
            #expect(throws: PrivateNetworkPairing.Problem.wrongHost(host)) { try subject.proposal(for: link(host: host)) }
        }
        #expect(service.requests.isEmpty)
        #expect(subject.sentence(for: PrivateNetworkPairing.Problem.wrongHost("evil.example.net"))
            == "That code is for evil.example.net, not for os.example.com, so this phone did not contact it.")
    }

    @Test func textThatIsNotThisAppsPairingLinkIsRefusedInPlainWords() throws {
        let subject = try pairing()
        #expect(throws: PrivateNetworkPairing.Problem.wrongScheme) { try subject.proposal(for: link(scheme: "humanwareos-mac")) }
        for text in ["", "hello", "https://os.example.com/", "humanwareos-ios://other?x=1", "has spaces in it"] {
            #expect(throws: PairingLink.Failure.unreadable) { try subject.proposal(for: text) }
        }
        #expect(throws: PairingLink.Failure.notHTTPS) { try subject.proposal(for: link().replacingOccurrences(of: "url=https", with: "url=http")) }
        #expect(throws: PairingLink.Failure.unreadable) { try subject.proposal(for: link(ticket: "short")) }
        let errors: [any Error] = [PairingLink.Failure.unreadable, PairingLink.Failure.notHTTPS, PairingLink.Failure.invalidHost,
                                   PrivateNetworkPairing.Problem.wrongScheme, PrivateNetworkPairing.Problem.notSaved,
                                   PairingError.ticketRefused, PairingError.unconfirmed, PairingError.refused("x"), PairingError.invalidResponse,
                                   URLError(.notConnectedToInternet)]
        for error in errors {
            let sentence = subject.sentence(for: error)
            #expect(sentence.hasSuffix("."), "\(error)")
            for word in ["token", "key", "endpoint", "HTTP", "error"] { #expect(!sentence.lowercased().contains(word.lowercased()), "\(sentence)") }
        }
    }

    @Test func pairingRegistersThePublicKeyAndKeepsTheAnswer() async throws {
        let service = Service()
        let store = MemoryPairingStore()
        let subject = try pairing(store: store, service: service)
        #expect(subject.current() == nil)
        let paired = try await subject.pair(subject.proposal(for: link()))
        #expect(paired.deviceId == deviceId)
        #expect(paired.name == "Test Phone")
        #expect(paired.pairedWith == "os.example.com")
        #expect(paired.captureURL.absoluteString == captureAddress)
        #expect(subject.current() == paired)
        #expect(store.load() == paired)
        let sent = try #require(service.requests.first)
        #expect(sent.url?.absoluteString == "https://os.example.com/voice-intake/devices/pair")
        let json = try JSONSerialization.jsonObject(with: try #require(sent.httpBody))
        let body = try #require(json as? [String: String])
        #expect(Set(body.keys) == ["ticket", "publicKey", "proof", "name", "model"], "the private key is never sent")
        #expect(body["publicKey"] == (try paired.key.publicKey()))
        #expect(PrivateNetworkState(paired) == .paired(name: "Test Phone", host: "os.example.com"))
    }

    @Test func aRefusedPairingStoresNothing() async throws {
        let store = MemoryPairingStore()
        let subject = try pairing(store: store, service: Service(status: 403, body: ["error": "invalid_ticket"]))
        let proposal = try subject.proposal(for: link())
        await #expect(throws: PairingError.ticketRefused) { try await subject.pair(proposal) }
        #expect(store.load() == nil)
        // An answer naming a capture address other than the confirmed one is refused too.
        let elsewhere = try pairing(store: store, service: Service(body: ["deviceId": deviceId, "captureUrl": "https://elsewhere.example.net/device/capture"]))
        await #expect(throws: PairingError.invalidResponse) { try await elsewhere.pair(elsewhere.proposal(for: link())) }
        #expect(store.load() == nil)
    }

    @Test func aPairingThePhoneCannotKeepIsSaidSoAndAnUnreadableOneCountsAsNone() async throws {
        let subject = try pairing(store: FailingStore())
        let proposal = try subject.proposal(for: link())
        await #expect(throws: PrivateNetworkPairing.Problem.notSaved) { try await subject.pair(proposal) }
        #expect(subject.current() == nil)
        #expect(subject.sentence(for: PrivateNetworkPairing.Problem.notSaved).contains("Revoke this phone on the Devices page"))
    }

    @Test func forgettingRemovesThePairingFromThisPhoneOnly() async throws {
        let service = Service()
        let store = MemoryPairingStore()
        let subject = try pairing(store: store, service: service)
        _ = try await subject.pair(subject.proposal(for: link()))
        #expect(subject.current() != nil)
        try subject.forget()
        #expect(subject.current() == nil)
        #expect(service.requests.count == 1, "forgetting tells the service nothing; revoking is done on the Devices page")
        #expect(PrivateNetworkState.forgetNote.contains("revoke this phone on the Devices page"))
    }

    @Test func theRowSaysWhetherAndWithWhomThePhoneIsPaired() throws {
        #expect(PrivateNetworkState(nil) == .notPaired)
        #expect(PrivateNetworkState.notPaired.summary == "Not paired")
        let paired = PairedDevice(deviceId: deviceId, captureURL: URL(string: captureAddress)!, pairedWith: "os.example.com", name: "Ariel’s iPhone",
                                  key: try DeviceKey.generate(secureEnclave: false))
        let state = PrivateNetworkState(paired)
        #expect(state.summary == "Ariel’s iPhone")
        #expect(state.detail == "Paired with os.example.com")
    }
}
