import CryptoKit
import Foundation

/// The signed request the capture service verifies on its paired-device path
/// (`services/voice-intake/devices.mjs`). Every signed line is a header the
/// service has before it reads the body, so it checks the signature first and
/// compares the body's digest once the body has arrived.
public enum DeviceSignature {
    public static let version = "HUMANWARE-DEVICE-SIGNATURE-V1"
    public static let pairingVersion = "HUMANWARE-DEVICE-PAIRING-V1"
    public static let deviceHeader = "X-Humanware-Device"
    public static let digestHeader = "X-Humanware-Content-SHA256"
    public static let signatureHeader = "X-Humanware-Signature"
    public static let capturePath = "/device/capture"

    /// The canonical request: version, method, path, device id, content type
    /// and lowercase hex SHA-256 of the body, one per line. The digest binds
    /// the body, so its length is not signed and a proxy may re-frame it.
    public static func canonical(method: String, path: String, deviceId: String, contentType: String, digest: String) -> String {
        [version, method, path, deviceId, contentType, digest].joined(separator: "\n")
    }

    /// What a device signs when it pairs, proving it holds the key it registers.
    public static func canonicalPairing(ticket: String, publicKey: String) -> String {
        [pairingVersion, ticket, publicKey].joined(separator: "\n")
    }

    /// Lowercase hex SHA-256 of a file, read in 1 MiB pieces.
    public static func digest(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// This device's own P-256 key. In the Secure Enclave where there is one: the
/// private key never exists outside it, and `data` is only the enclave's
/// wrapped reference, usable on this device alone. Elsewhere (a simulator, a
/// Mac without one) it is a software key whose raw bytes are `data`. Either way
/// `data` is kept only in this device's Keychain and never sent.
public struct DeviceKey: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case secureEnclave, software }
    public let kind: Kind
    let data: Data

    init(kind: Kind, data: Data) {
        self.kind = kind
        self.data = data
    }

    /// A new key, in the Secure Enclave when `secureEnclave` is true and the device has one.
    public static func generate(secureEnclave: Bool = SecureEnclave.isAvailable) throws -> DeviceKey {
        if secureEnclave {
            return DeviceKey(kind: .secureEnclave, data: try SecureEnclave.P256.Signing.PrivateKey().dataRepresentation)
        }
        return DeviceKey(kind: .software, data: P256.Signing.PrivateKey().rawRepresentation)
    }

    /// The public key as base64 SubjectPublicKeyInfo DER, the form the service stores.
    public func publicKey() throws -> String {
        switch kind {
        case .secureEnclave: try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: data).publicKey.derRepresentation.base64EncodedString()
        case .software: try P256.Signing.PrivateKey(rawRepresentation: data).publicKey.derRepresentation.base64EncodedString()
        }
    }

    /// ECDSA P-256 over SHA-256 of `message`, DER-encoded.
    public func sign(_ message: String) throws -> Data {
        let bytes = Data(message.utf8)
        switch kind {
        case .secureEnclave: return try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: data).signature(for: bytes).derRepresentation
        case .software: return try P256.Signing.PrivateKey(rawRepresentation: data).signature(for: bytes).derRepresentation
        }
    }
}

/// This device's pairing, as the service recorded it.
public struct PairedDevice: Codable, Sendable, Equatable {
    public let deviceId: String
    /// Where paired captures go, as the pairing named it: `/device/capture` beside the Devices page.
    public let captureURL: URL
    /// The private-domain host the owner confirmed pairing with.
    public let pairedWith: String
    /// The name this device paired under.
    public let name: String
    public let key: DeviceKey

    public init(deviceId: String, captureURL: URL, pairedWith: String, name: String, key: DeviceKey) {
        self.deviceId = deviceId
        self.captureURL = captureURL
        self.pairedWith = pairedWith
        self.name = name
        self.key = key
    }

    public var captureHost: String { PairingLink.hostAndPort(captureURL) }
}

/// A pairing request: the private domain's pairing address, the capture
/// address this device will send to, and a one-time ticket, from the Devices
/// page's link (on a Mac) or, later, its QR code. Anyone can make such a link,
/// so it decides nothing by itself: the app names both hosts and pairs only
/// when the owner confirms.
public struct PairingLink: Sendable, Equatable {
    public let endpoint: URL
    public let captureURL: URL
    public let ticket: String

    /// The private host (and any port) the owner is asked to pair with.
    public var origin: String { Self.hostAndPort(endpoint) }
    /// The host (and any port) this device's captures will go to.
    public var captureHost: String { Self.hostAndPort(captureURL) }

    public enum Failure: Error, Equatable, Sendable {
        /// Not a pairing link at all.
        case unreadable
        /// An address is not https, or carries a user name or password.
        case notHTTPS
        /// An address's host has anything but ASCII letters, digits, dots and hyphens.
        case invalidHost
    }

    /// Reads `<scheme>://pair?url=<https pairing address>&capture=<https capture address>&ticket=<ticket>`.
    public static func parse(_ url: URL) throws -> PairingLink {
        guard url.host == "pair", let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let address = items.first(where: { $0.name == "url" })?.value,
              let capture = items.first(where: { $0.name == "capture" })?.value,
              let ticket = items.first(where: { $0.name == "ticket" })?.value,
              ticket.range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil
        else { throw Failure.unreadable }
        return PairingLink(endpoint: try https(address), captureURL: try https(capture), ticket: ticket)
    }

    /// An https address with a plain host, checked before any percent-decoding,
    /// so an encoded or control character can never reach the question.
    static func https(_ address: String) throws -> URL {
        // Foundation would turn a Unicode host into punycode; the address must already be printable ASCII.
        guard address.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7F }) else { throw Failure.invalidHost }
        guard let parts = URLComponents(string: address) else { throw Failure.unreadable }
        guard parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil, parts.fragment == nil,
              let host = parts.encodedHost, !host.isEmpty
        else { throw Failure.notHTTPS }
        guard host.range(of: "^[A-Za-z0-9.-]+$", options: .regularExpression) != nil, let url = parts.url else { throw Failure.invalidHost }
        return url
    }

    /// The host as written, never decoded: a punycode name is shown as punycode, so no lookalike reaches the question.
    static func hostAndPort(_ url: URL) -> String {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let host = components?.encodedHost ?? ""
        return components?.port.map { "\(host):\($0)" } ?? host
    }
}

public enum PairingError: Error, Equatable, Sendable {
    /// The service refused the ticket: used, expired or unknown.
    case ticketRefused
    /// The service could not tell the owner about the pairing, so it undid it.
    case unconfirmed
    /// The service refused the request for another reason, in its own words.
    case refused(String)
    /// The service answered with something that is not a pairing.
    case invalidResponse
}

/// Sends one request and returns its answer. URLSession in the app, a fake in tests.
public typealias PairingTransport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

public enum Pairing {
    /// Registers `key` with the private domain under the link's ticket and
    /// returns the pairing to store. Only the public key and a proof that this
    /// device holds the private key are sent. The pairing address is never
    /// followed elsewhere: an answer from any other address is refused, and so
    /// is one naming a capture address other than the one the owner confirmed.
    public static func pair(_ link: PairingLink, device: CaptureDevice, key: DeviceKey,
                            transport: PairingTransport = Pairing.urlSession) async throws -> PairedDevice {
        let publicKey = try key.publicKey()
        let proof = try key.sign(DeviceSignature.canonicalPairing(ticket: link.ticket, publicKey: publicKey))
        var request = URLRequest(url: link.endpoint, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "ticket": link.ticket, "publicKey": publicKey, "proof": proof.base64EncodedString(),
            "name": device.name, "model": device.model,
        ], options: [.sortedKeys])
        let (data, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse,
              http.url.map({ $0.host == link.endpoint.host && $0.port == link.endpoint.port && $0.path == link.endpoint.path }) ?? true
        else { throw PairingError.invalidResponse }
        let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard http.statusCode == 201 else {
            if http.statusCode == 403, reply?["error"] as? String == "invalid_ticket" { throw PairingError.ticketRefused }
            if reply?["error"] as? String == "pairing_unconfirmed" { throw PairingError.unconfirmed }
            throw PairingError.refused(reply?["error"] as? String ?? "HTTP \(http.statusCode)")
        }
        guard let deviceId = reply?["deviceId"] as? String,
              deviceId.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil,
              let address = reply?["captureUrl"] as? String, let captureURL = try? PairingLink.https(address),
              captureURL == link.captureURL
        else { throw PairingError.invalidResponse }
        return PairedDevice(deviceId: deviceId, captureURL: captureURL, pairedWith: link.origin, name: device.name, key: key)
    }

    /// An ephemeral session: no cookies, cache or stored credentials take part in pairing.
    public static let urlSession: PairingTransport = { request in
        try await URLSession(configuration: .ephemeral).data(for: request)
    }
}

/// Where this device's pairing is kept.
public protocol PairingStore: Sendable {
    func load() throws -> PairedDevice?
    func save(_ device: PairedDevice) throws
    func remove() throws
}

/// The pairing in one Keychain item on this device only, like the token credential.
public struct KeychainPairingStore: PairingStore {
    let item: KeychainItem

    public init(service: String = "humanware.paired-device", accessGroup: String? = nil) {
        item = KeychainItem(service: service, accessGroup: accessGroup)
    }

    public func load() throws -> PairedDevice? { try item.load().map { try JSONDecoder().decode(PairedDevice.self, from: $0) } }
    public func save(_ device: PairedDevice) throws { try item.save(try JSONEncoder().encode(device)) }
    public func remove() throws { try item.remove() }
}

public final class MemoryPairingStore: PairingStore, @unchecked Sendable {
    private let lock = NSLock()
    private var device: PairedDevice?

    public init(_ device: PairedDevice? = nil) { self.device = device }
    public func load() -> PairedDevice? { lock.withLock { device } }
    public func save(_ device: PairedDevice) { lock.withLock { self.device = device } }
    public func remove() { lock.withLock { device = nil } }
}

/// Signs each capture upload with this device's key. Read at send time, so
/// pairing or unpairing takes effect on the next attempt.
public struct PairedCredentials: CaptureCredentialProvider {
    public let store: any PairingStore

    public init(store: any PairingStore) { self.store = store }

    public func headers() async throws -> [String: String] {
        guard let device = try store.load() else { throw CaptureError.notEnrolled }
        return [DeviceSignature.deviceHeader: device.deviceId]
    }

    public func sign(_ request: inout URLRequest, bodyFile: URL) throws {
        guard let device = try store.load() else { throw CaptureError.notEnrolled }
        let digest = try DeviceSignature.digest(of: bodyFile)
        let canonical = DeviceSignature.canonical(
            method: request.httpMethod ?? "POST", path: request.url?.path ?? DeviceSignature.capturePath,
            deviceId: device.deviceId, contentType: request.value(forHTTPHeaderField: "Content-Type") ?? "", digest: digest)
        request.setValue(device.deviceId, forHTTPHeaderField: DeviceSignature.deviceHeader)
        request.setValue(digest, forHTTPHeaderField: DeviceSignature.digestHeader)
        request.setValue(try device.key.sign(canonical).base64EncodedString(), forHTTPHeaderField: DeviceSignature.signatureHeader)
    }
}
