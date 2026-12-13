import Foundation
import Testing
@testable import HumanwareKit

// Neutral fixtures only: example hosts, a made-up device, no real credentials.
private let code = #"{"v":1,"host":"Intake.Example.com","device":"test-iphone","clientId":"abc.access","clientSecret":"s3cret"}"#

@Test func enrollmentCodeIsAcceptedOnlyForThisBuildsCaptureHost() throws {
    let payload = try EnrollmentPayload.parse("  \(code)\n", captureHost: "intake.example.com")
    #expect(DeviceCredential(payload).headers == ["CF-Access-Client-Id": "abc.access", "CF-Access-Client-Secret": "s3cret"])
    #expect(throws: EnrollmentPayload.Failure.wrongHost("Intake.Example.com")) { try EnrollmentPayload.parse(code, captureHost: "intake.example.net") }
    #expect(throws: EnrollmentPayload.Failure.unreadable) { try EnrollmentPayload.parse("https://example.com/not-a-code", captureHost: "intake.example.com") }
    #expect(throws: EnrollmentPayload.Failure.unsupportedVersion(2)) {
        try EnrollmentPayload.parse(code.replacingOccurrences(of: #""v":1"#, with: #""v":2"#), captureHost: "intake.example.com")
    }
    #expect(throws: EnrollmentPayload.Failure.incomplete) {
        try EnrollmentPayload.parse(code.replacingOccurrences(of: "s3cret", with: ""), captureHost: "intake.example.com")
    }
}

@Test func aGenericBuildSendsToTheCodesOwnHostOnlyWhenItIsAPlainHostName() throws {
    let credential = DeviceCredential(try EnrollmentPayload.parse(code, captureHost: nil))
    #expect(credential.host == "intake.example.com")
    #expect(credential.captureURL?.absoluteString == "https://intake.example.com/capture")
    for host in ["intake.example.com/evil", "https://intake.example.com", "intake.example.com:8443", "user@intake.example.com", "localhost", "10.0.0.1", ""] {
        let bad = code.replacingOccurrences(of: "Intake.Example.com", with: host)
        #expect(throws: EnrollmentPayload.Failure.invalidHost(host)) { try EnrollmentPayload.parse(bad, captureHost: nil) }
    }
    // A credential stored before the host was kept still decodes, and has no address of its own.
    let old = try JSONDecoder().decode(DeviceCredential.self, from: Data(#"{"device":"d","clientId":"i","clientSecret":"s"}"#.utf8))
    #expect(old.host == nil && old.captureURL == nil)
}

@Test func storedCredentialsFollowTheStoreAndReportNotEnrolled() async throws {
    let store = MemoryCredentialStore()
    let provider = StoredCredentials(store: store)
    await #expect(throws: CaptureError.notEnrolled) { try await provider.headers() }
    store.save(DeviceCredential(device: "test-iphone", clientId: "id", clientSecret: "secret"))
    #expect(try await provider.headers() == ["CF-Access-Client-Id": "id", "CF-Access-Client-Secret": "secret"])
    store.remove()
    await #expect(throws: CaptureError.notEnrolled) { try await provider.headers() }
}
