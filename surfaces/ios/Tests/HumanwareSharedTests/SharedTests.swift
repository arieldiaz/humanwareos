import CoreGraphics
import Foundation
import HumanwareKit
import ImageIO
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
    #expect(configuration.dashboardPageURL.absoluteString == "https://os.example.com/dashboard/")
    #expect(configuration.dashboardURL.absoluteString == "https://os.example.com/dashboard/data.json")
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

/// A one-pixel JPEG carrying the given EXIF fields, as a camera would write them.
private func photo(exif: [CFString: Any]) throws -> Data {
    let context = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    let image = try #require(context.makeImage())
    let data = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, [kCGImagePropertyExifDictionary: exif] as CFDictionary)
    #expect(CGImageDestinationFinalize(destination))
    return data as Data
}

@Test func aPhotoIsTimedByWhenItWasTakenNotWhenItWasSent() throws {
    let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))
    let now = Date(timeIntervalSince1970: 1_800_000_000) // 2027-01-15T08:00:00Z
    let at = { (iso: String) in try Date.ISO8601FormatStyle().parse(iso) }
    // The photo's own offset wins over the zone the phone is in now.
    let lunch = try photo(exif: [kCGImagePropertyExifDateTimeOriginal: "2027:01:14 12:31:05", kCGImagePropertyExifOffsetTimeOriginal: "-08:00"])
    #expect(PhotoTimestamp.takenAt(lunch, assuming: tokyo, now: now) == (try at("2027-01-14T20:31:05Z")))
    // Without an offset the wall-clock time is read where the phone is.
    let plain = try photo(exif: [kCGImagePropertyExifDateTimeOriginal: "2027:01:14 12:31:05"])
    #expect(PhotoTimestamp.takenAt(plain, assuming: tokyo, now: now) == (try at("2027-01-14T03:31:05Z")))
    // A scan has only the digitized time.
    let scanned = try photo(exif: [kCGImagePropertyExifDateTimeDigitized: "2026:12:25 09:00:00", kCGImagePropertyExifOffsetTimeDigitized: "+05:30"])
    #expect(PhotoTimestamp.takenAt(scanned, assuming: tokyo, now: now) == (try at("2026-12-25T03:30:00Z")))
    // No date, an unset clock, a time that has not happened, or bytes that are no photo: the caller uses now.
    #expect(PhotoTimestamp.takenAt(try photo(exif: [:]), assuming: tokyo, now: now) == nil)
    #expect(PhotoTimestamp.takenAt(try photo(exif: [kCGImagePropertyExifDateTimeOriginal: "0000:00:00 00:00:00"]), assuming: tokyo, now: now) == nil)
    #expect(PhotoTimestamp.takenAt(try photo(exif: [kCGImagePropertyExifDateTimeOriginal: "2027:02:30 10:00:00"]), assuming: tokyo, now: now) == nil)
    #expect(PhotoTimestamp.takenAt(try photo(exif: [kCGImagePropertyExifDateTimeOriginal: "2027:01:16 10:00:00"]), assuming: tokyo, now: now) == nil)
    #expect(PhotoTimestamp.takenAt(Data("not a photo".utf8), assuming: tokyo, now: now) == nil)
    #expect(PhotoTimestamp.timeZone("+14:00")?.secondsFromGMT() == 50_400)
    #expect(PhotoTimestamp.timeZone("0800") == nil)
}

@Test func aMarkedShareTakesTheMarkAsItsContextAndTimesEachPhotoFromItself() throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000) // 2027-01-15T08:00:00Z
    let lunchAt = try Date.ISO8601FormatStyle().parse("2027-01-14T20:31:05Z")
    let lunch = SharedFile(data: try photo(exif: [kCGImagePropertyExifDateTimeOriginal: "2027:01:14 12:31:05", kCGImagePropertyExifOffsetTimeOriginal: "-08:00"]),
                           fileName: "IMG_0003.jpeg")
    let screenshot = SharedFile(data: try photo(exif: [:]), fileName: "Screenshot.jpeg")
    let page = try #require(URL(string: "https://example.com/recipe"))
    let items = SharedItems(links: [page], files: [lunch, screenshot])
    #expect(items.takenTimes(now: now) == [lunchAt, nil])

    let meal = items.drafts(note: "half portion", context: "works", mark: .meal, capturedAt: now)
    #expect(meal.map(\.context) == ["meal", "meal", "meal"], "a mark replaces the selected inbox")
    #expect(meal.map(\.capturedAt) == [lunchAt, now.addingTimeInterval(0.001), now.addingTimeInterval(0.002)],
            "a photo with a date is filed when it was taken; anything else, now")
    #expect(meal.map(\.note) == ["half portion", "half portion", "half portion"])

    // Unmarked, a share is timed now, as before: nothing shows the owner the photo's own date.
    let plain = items.drafts(note: nil, context: "works", capturedAt: now)
    #expect(plain.map(\.context) == ["works", "works", "works"])
    #expect(plain.map(\.capturedAt) == [now, now.addingTimeInterval(0.001), now.addingTimeInterval(0.002)])

    // Shared text alone can be a meal or a journal entry too.
    let typed = SharedItems(texts: ["Two eggs and toast"]).drafts(note: nil, context: nil, mark: .journal, capturedAt: now)
    #expect(typed.map(\.content) == [.note("Two eggs and toast")])
    #expect(typed.map(\.context) == ["journal"])
}

@Test func marksAreTheContextNamesCaptureIntakeKnows() {
    #expect(CaptureMark.allCases.map(\.rawValue) == ["meal", "journal"])
    for mark in CaptureMark.allCases {
        #expect(mark.rawValue.range(of: "^[a-z0-9-]{1,32}$", options: .regularExpression) != nil, "intake ignores any other context")
        #expect(!mark.label.isEmpty && !mark.explanation.isEmpty)
    }
}

@Test func dictationKeepsWhatWasSaidBeforeAPause() {
    var said = DictatedText()
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    /// The recognizer reports `partial` after `gap` seconds: a fraction of a second inside a phrase, longer after a pause.
    func hear(_ partial: String, after gap: TimeInterval = 0.2) {
        clock += gap
        said.hear(partial, at: clock)
    }
    for partial in ["Two", "Two eggs", "Two eggs and toast"] { hear(partial) }
    // A correction inside a phrase replaces it, even shorter and beginning differently.
    hear("2 eggs and toast")
    #expect(said.text == "2 eggs and toast")
    // Punctuation settles after the speaker stops; it is still the same phrase.
    hear("2 eggs and toast.", after: 1.5)
    #expect(said.text == "2 eggs and toast.")
    // After a pause the recognizer starts over with only the new phrase, whatever its length.
    hear("And a large coffee with oat milk", after: 2)
    #expect(said.text == "2 eggs and toast. And a large coffee with oat milk")
    hear("And a large coffee with oat milk please")
    hear("And a large coffee with oat milk")
    hear("And a large coffee with almond milk", after: 0.3)
    #expect(said.text == "2 eggs and toast. And a large coffee with almond milk")
    // A new phrase that happens to begin with the same word is still much shorter than the last.
    hear("And", after: 2)
    hear("And half the toast")
    #expect(said.text == "2 eggs and toast. And a large coffee with almond milk And half the toast")
    // An empty report loses nothing.
    hear("  ")
    hear("Done", after: 1)
    #expect(said.text == "2 eggs and toast. And a large coffee with almond milk And half the toast Done")
    #expect(DictatedText().text.isEmpty)
}

@Test func elapsedClockMovesInTenthsFromTheFirstInstant() {
    #expect(ElapsedClock.text(0) == "0:00.0")
    #expect(ElapsedClock.text(0.1) == "0:00.1")
    #expect(ElapsedClock.text(0.99) == "0:00.9")
    #expect(ElapsedClock.text(65.37) == "1:05.3")
    #expect(ElapsedClock.text(3605.3) == "1:00:05.3")
    #expect(ElapsedClock.text(-2) == "0:00.0")
    #expect(ElapsedClock.text(.infinity) == "0:00.0")
}
