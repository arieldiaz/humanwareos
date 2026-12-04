import Foundation
import HumanwareKit
import Testing
import UniformTypeIdentifiers
@testable import HumanwareShared

// Neutral fixtures only: example hosts, a made-up device, no real credentials.
private func info(_ overrides: [String: Any] = [:], remove: [String] = []) -> [String: Any] {
    var values: [String: Any] = [
        "CaptureHost": "intake.example.com", "PrivateHost": "os.example.com", "AppGroup": "group.com.example.humanware",
        "KeychainGroup": "TEAMID.com.example.humanware", "Contexts": "life:Life:287CC7:6aafe8 works:Side_Work:E86C2D:FF925C",
    ]
    values.merge(overrides) { $1 }
    for key in remove { values[key] = nil }
    return ["Humanware": values, "CFBundleShortVersionString": "1.2", "CFBundleVersion": "34"]
}

@Test func configurationBuildsHTTPSAddressesFromHosts() throws {
    let configuration = try AppConfiguration(info: info())
    #expect(configuration.captureURL.absoluteString == "https://intake.example.com/capture")
    #expect(configuration.privateOrigin.absoluteString == "https://os.example.com/")
    #expect(configuration.threadsURL.absoluteString == "https://os.example.com/capture/threads")
    #expect(configuration.todayURL.absoluteString == "https://os.example.com/")
    #expect(configuration.clientLabel == "ios/1.2 (34)")
    #expect(configuration.contexts == [
        CaptureContext(id: "life", label: "Life", lightHex: "287CC7", darkHex: "6AAFE8"),
        CaptureContext(id: "works", label: "Side Work", lightHex: "E86C2D", darkHex: "FF925C"),
    ])
    let custom = try AppConfiguration(info: info(["CapturePath": "in", "ThreadsPath": "/feed/threads", "TodayPath": "/sessions/", "Contexts": ""]))
    #expect(custom.captureURL.path == "/in")
    #expect(custom.threadsURL.path == "/feed/threads")
    #expect(custom.todayURL.absoluteString == "https://os.example.com/sessions/")
    #expect(custom.contexts.isEmpty)
}

@Test func configurationRefusesMissingUnsubstitutedOrMalformedValues() {
    #expect(throws: ConfigurationError.missing("Humanware")) { try AppConfiguration(info: [:]) }
    #expect(throws: ConfigurationError.missing("CaptureHost")) { try AppConfiguration(info: info(remove: ["CaptureHost"])) }
    #expect(throws: ConfigurationError.missing("PrivateHost")) { try AppConfiguration(info: info(["PrivateHost": "$(HW_PRIVATE_HOST)"])) }
    #expect(throws: ConfigurationError.missing("AppGroup")) { try AppConfiguration(info: info(["AppGroup": "  "])) }
    #expect(throws: ConfigurationError.invalid("intake.example.com/evil")) { try AppConfiguration(info: info(["CaptureHost": "intake.example.com/evil"])) }
    for bad in ["life:Life:287CC7", "Life:Life:287CC7:6AAFE8", "life::287CC7:6AAFE8", "life:Life:28:6AAFE8", "life:Life:ZZZZZZ:6AAFE8"] {
        #expect(throws: ConfigurationError.invalid(bad)) { try AppConfiguration(info: info(["Contexts": bad])) }
    }
    #expect((try? AppConfiguration(info: info(remove: ["KeychainGroup"])))?.keychainGroup == nil)
}

@Test func enrollmentCodeIsAcceptedOnlyForThisBuildsCaptureHost() throws {
    let code = #"{"v":1,"host":"Intake.Example.com","device":"test-iphone","clientId":"abc.access","clientSecret":"s3cret"}"#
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

@Test func storedCredentialsFollowTheStoreAndReportNotEnrolled() async throws {
    let store = MemoryCredentialStore()
    let provider = StoredCredentials(store: store)
    await #expect(throws: CaptureError.notEnrolled) { try await provider.headers() }
    store.save(DeviceCredential(device: "test-iphone", clientId: "id", clientSecret: "secret"))
    #expect(try await provider.headers() == ["CF-Access-Client-Id": "id", "CF-Access-Client-Secret": "secret"])
    store.remove()
    await #expect(throws: CaptureError.notEnrolled) { try await provider.headers() }
}

@Test func sharedItemsBecomeOneCapturePerFileOrLinkWithTheOwnersNote() throws {
    let at = Date(timeIntervalSince1970: 1_800_000_000)
    let photo = SharedFile(data: Data([0xFF, 0xD8, 0xFF]), fileName: "IMG_0001.jpg")
    let page = try #require(URL(string: "https://example.com/article"))
    let both = SharedItems(links: [page, URL(fileURLWithPath: "/tmp/x"), try #require(URL(string: "slack://open"))], texts: [" Article title "], files: [photo])
        .drafts(note: " Read later ", context: "works", capturedAt: at)
    #expect(both.map(\.content) == [.file(photo.data, fileName: "IMG_0001.jpg"), .link(page)], "only web links are links")
    #expect(both.map(\.note) == ["Read later\n\nArticle title", "Read later\n\nArticle title"])
    #expect(both.map(\.context) == ["works", "works"])
    #expect(both.map(\.capturedAt) == [at, at.addingTimeInterval(0.001)], "captures never share a capture time")

    let text = SharedItems(texts: ["Buy stamps", "  "]).drafts(note: nil, context: nil, capturedAt: at)
    #expect(text.map(\.content) == [.note("Buy stamps")])
    #expect(text[0].note == nil && text[0].context == nil)
    #expect(SharedItems(links: [page]).drafts(note: "", context: nil)[0].note == nil)
    #expect(SharedItems().drafts(note: "typed only", context: nil).map(\.content) == [.note("typed only")])
    #expect(SharedItems().drafts(note: " ", context: nil).isEmpty)
    #expect(SharedItems().isEmpty && !SharedItems(texts: ["x"]).isEmpty)
}

@Test func theEnvironmentQueuesIntoTheSharedContainerWithTheStoredCredential() async throws {
    let container = FileManager.default.temporaryDirectory.appendingPathComponent("hw-shared-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: container) }
    let store = MemoryCredentialStore()
    let environment = try CaptureEnvironment(configuration: try AppConfiguration(info: info()), device: CaptureDevice(name: "Test iPhone", model: "iPhone"),
                                             credentials: store, container: container)
    let queued = try await environment.queue.enqueue(CaptureDraft(.note("Buy stamps")))
    #expect(queued.client == "ios/1.2 (34)")
    #expect(FileManager.default.fileExists(atPath: container.appendingPathComponent("capture-queue/\(queued.sequenceKey).json").path))
    let result = await environment.queue.dispatch(NoUploads(), now: true)
    #expect(result.unauthorized && result.started == 0, "with no credential nothing is sent and nothing is lost")
    #expect(try await environment.queue.pending().count == 1)
    // One background session per process kind, named from the App Group.
    let app = environment.uploadSessionIdentifier(.app), share = environment.uploadSessionIdentifier(.share)
    #expect(app != share && app.hasPrefix(environment.configuration.appGroup + "."))
    #expect(environment.uploader(forSession: share) == .share && environment.uploader(forSession: "other") == nil)
    #expect(environment.threadCache.lastPathComponent == "threads.json")
    #expect(environment.recordings.directory == container.appendingPathComponent("recordings", isDirectory: true))
    let identity = environment.newRecording(context: "life")
    #expect(identity.device == CaptureDevice(name: "Test iPhone", model: "iPhone") && identity.client == "ios/1.2 (34)")
    #expect(identity.context == "life")
    #expect(await environment.reconcileRecordings().isEmpty)
}

@Test @MainActor func aSharedSheetLoadsFilesLinksAndTextAndCountsWhatItCannotSend() async throws {
    let photo = NSItemProvider(item: Data([0xFF, 0xD8, 0xFF]) as NSData, typeIdentifier: UTType.jpeg.identifier)
    photo.suggestedName = "IMG_0002.HEIC"
    let pdf = NSItemProvider(item: Data("%PDF-1.7".utf8) as NSData, typeIdentifier: UTType.pdf.identifier)
    let page = NSItemProvider(object: try #require(URL(string: "https://example.com/article")) as NSURL)
    let text = NSItemProvider(object: "Article title" as NSString)
    let video = NSItemProvider(item: Data([0, 0, 0]) as NSData, typeIdentifier: UTType.mpeg4Movie.identifier)
    let items = await SharedItems.load(from: [photo, pdf, page, text, video])
    #expect(items.files == [SharedFile(data: Data([0xFF, 0xD8, 0xFF]), fileName: "IMG_0002.jpeg"), SharedFile(data: Data("%PDF-1.7".utf8), fileName: "Shared-2.pdf")])
    #expect(items.links == [URL(string: "https://example.com/article")])
    #expect(items.texts == ["Article title"])
    #expect(items.skipped == 1)
}

/// A session that is never asked to upload in these tests.
private struct NoUploads: UploadSession {
    let identifier = "test"
    func upload(_ request: URLRequest, body: URL, label: String, notBefore: Date?) throws -> Int { throw URLError(.cancelled) }
    func outstanding() async -> [Int: String] { [:] }
    func cancel(_ task: Int) {}
}
