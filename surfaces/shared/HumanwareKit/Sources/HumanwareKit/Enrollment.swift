import Foundation

/// What the enrollment code shown on the private domain carries: this device's
/// own capture credential. The page that draws it is `surfaces/domain/enroll`,
/// and its tests pin the same keys and limits.
///
/// The code is a JSON object, as text in a QR code:
/// `{"v":1,"host":"intake.example.com","device":"iphone","clientId":"…","clientSecret":"…"}`
public struct EnrollmentPayload: Codable, Sendable, Equatable {
    public let v: Int
    /// Capture host the credential is for.
    public let host: String
    /// The name the credential was issued under, shown in the app and at the edge.
    public let device: String
    public let clientId: String
    public let clientSecret: String

    public enum Failure: Error, Equatable, Sendable {
        case unreadable
        case unsupportedVersion(Int)
        /// The code was issued for a different capture host than this build talks to.
        case wrongHost(String)
        /// The host is not a plain DNS name, so no `https` address can be made from it.
        case invalidHost(String)
        case incomplete
    }

    /// Decodes and checks a scanned or pasted code. A build with its own
    /// capture host (iOS) passes it, so a code from anywhere else can never
    /// redirect captures or be stored. A generic build (the Mac app) passes
    /// nil and sends to the code's own host, which it shows to the owner.
    public static func parse(_ text: String, captureHost: String?) throws -> EnrollmentPayload {
        guard let data = text.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let payload = try? JSONDecoder().decode(EnrollmentPayload.self, from: data) else { throw Failure.unreadable }
        guard payload.v == 1 else { throw Failure.unsupportedVersion(payload.v) }
        if let captureHost, payload.host.lowercased() != captureHost.lowercased() { throw Failure.wrongHost(payload.host) }
        guard Self.isHostName(payload.host) else { throw Failure.invalidHost(payload.host) }
        guard !payload.clientId.isEmpty, !payload.clientSecret.isEmpty, !payload.device.isEmpty,
              payload.clientId.count <= 200, payload.clientSecret.count <= 200, payload.device.count <= 100
        else { throw Failure.incomplete }
        return payload
    }

    /// The enrollment page's rule: lowercase letters, digits and dashes in
    /// dot-separated labels, ending in a top-level name. No scheme, port, path or user.
    static func isHostName(_ host: String) -> Bool {
        let host = host.lowercased()
        return host.count <= 253
            && host.range(of: "^([a-z0-9]([a-z0-9-]*[a-z0-9])?\\.)+[a-z]{2,}$", options: .regularExpression) != nil
    }
}

/// The stored credential and the headers it becomes on every capture request.
public struct DeviceCredential: Codable, Sendable, Equatable {
    public let device: String
    public let clientId: String
    public let clientSecret: String
    /// The capture host from the code. Credentials stored before it was kept have none.
    public let host: String?

    public init(device: String, clientId: String, clientSecret: String, host: String? = nil) {
        self.device = device
        self.clientId = clientId
        self.clientSecret = clientSecret
        self.host = host?.lowercased()
    }

    public init(_ payload: EnrollmentPayload) {
        self.init(device: payload.device, clientId: payload.clientId, clientSecret: payload.clientSecret, host: payload.host)
    }

    public var headers: [String: String] {
        ["CF-Access-Client-Id": clientId, "CF-Access-Client-Secret": clientSecret]
    }

    /// `https://<host>/capture`, for a build that takes its capture host from the code.
    public var captureURL: URL? {
        guard let host, EnrollmentPayload.isHostName(host) else { return nil }
        return URL(string: "https://\(host)/capture")
    }
}
