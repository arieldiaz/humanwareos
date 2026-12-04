import Foundation

/// What the enrollment code shown on the private domain carries: this device's
/// own capture credential. The page that draws it is `surfaces/domain/enroll`,
/// and its tests pin the same keys and limits; no credential has been issued.
///
/// The code is a JSON object, as text in a QR code:
/// `{"v":1,"host":"intake.example.com","device":"iphone","clientId":"…","clientSecret":"…"}`
public struct EnrollmentPayload: Codable, Sendable, Equatable {
    public let v: Int
    /// Capture host the credential is for; must match the build's own.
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
        case incomplete
    }

    /// Decodes and checks a scanned or pasted code against the build's capture host,
    /// so a code from anywhere else can never redirect captures or be stored.
    public static func parse(_ text: String, captureHost: String) throws -> EnrollmentPayload {
        guard let data = text.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let payload = try? JSONDecoder().decode(EnrollmentPayload.self, from: data) else { throw Failure.unreadable }
        guard payload.v == 1 else { throw Failure.unsupportedVersion(payload.v) }
        guard payload.host.lowercased() == captureHost.lowercased() else { throw Failure.wrongHost(payload.host) }
        guard !payload.clientId.isEmpty, !payload.clientSecret.isEmpty, !payload.device.isEmpty,
              payload.clientId.count <= 200, payload.clientSecret.count <= 200, payload.device.count <= 100
        else { throw Failure.incomplete }
        return payload
    }
}

/// The stored credential and the headers it becomes on every capture request.
public struct DeviceCredential: Codable, Sendable, Equatable {
    public let device: String
    public let clientId: String
    public let clientSecret: String

    public init(device: String, clientId: String, clientSecret: String) {
        self.device = device
        self.clientId = clientId
        self.clientSecret = clientSecret
    }

    public init(_ payload: EnrollmentPayload) {
        self.init(device: payload.device, clientId: payload.clientId, clientSecret: payload.clientSecret)
    }

    public var headers: [String: String] {
        ["CF-Access-Client-Id": clientId, "CF-Access-Client-Secret": clientSecret]
    }
}
