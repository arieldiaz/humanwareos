import AVFAudio
import Carbon.HIToolbox
import Foundation
import HumanwareKit
import Testing
@testable import Capture

// Neutral fixtures only: example hosts, a made-up Mac, no real credentials. Nothing here touches the network.
private let enrolled = DeviceCredential(device: "test-mac", clientId: "test-id", clientSecret: "test-secret", host: "intake.example.com")
private let code = #"{"v":1,"host":"intake.example.com","device":"test-mac","clientId":"test-id","clientSecret":"test-secret"}"#

/// The system's upload daemon, faked: it keeps each request and body and finishes a task when told.
private final class FakeSession: UploadSession, @unchecked Sendable {
    struct Upload { let task: Int; let label: String; let request: URLRequest; let body: Data }
    let identifier = "test"
    private let lock = NSLock()
    private var all: [Upload] = []
    private var open: [Int: String] = [:]

    var uploads: [Upload] { lock.withLock { all } }

    func upload(_ request: URLRequest, body: URL, label: String, notBefore: Date?) throws -> Int {
        let data = try Data(contentsOf: body)
        return lock.withLock {
            let upload = Upload(task: all.count + 1, label: label, request: request, body: data)
            all.append(upload)
            open[upload.task] = label
            return upload.task
        }
    }

    func outstanding() async -> [Int: String] { lock.withLock { open } }
    func cancel(_ task: Int) { _ = lock.withLock { open.removeValue(forKey: task) } }

    func finish(_ upload: Upload, _ result: UploadResult) -> UploadCompletion {
        _ = lock.withLock { open.removeValue(forKey: upload.task) }
        return UploadCompletion(session: identifier, task: upload.task, label: upload.label, result: result)
    }
}

private func json(_ status: Int, _ body: String) -> UploadResult {
    .response(status: status, contentType: "application/json", body: Data(body.utf8))
}

/// One multipart part's headers and value, by field name.
private func part(_ body: Data, _ name: String) -> (headers: String, value: Data)? {
    let marker = Data("Content-Disposition: form-data; name=\"\(name)\"".utf8)
    guard let start = body.range(of: marker),
          let blank = body.range(of: Data("\r\n\r\n".utf8), in: start.upperBound..<body.endIndex),
          let end = body.range(of: Data("\r\n--".utf8), in: blank.upperBound..<body.endIndex) else { return nil }
    return (String(decoding: body[start.lowerBound..<blank.lowerBound], as: UTF8.self), body[blank.upperBound..<end.lowerBound])
}

private func field(_ body: Data, _ name: String) -> String? { part(body, name).map { String(decoding: $0.value, as: UTF8.self) } }

@MainActor
private final class Harness {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CaptureTests-\(UUID().uuidString)", isDirectory: true)
    let session = FakeSession()
    let store: MemoryCredentialStore
    let capture: MacCapture
    var notices: [CaptureNotice] = []

    init(_ credential: DeviceCredential? = enrolled, patience: Duration = .seconds(60)) {
        store = MemoryCredentialStore(credential)
        capture = MacCapture(directory: folder, device: CaptureDevice(name: "Test Mac", model: "Mac15,3"),
                             clientLabel: "macos/1.2 (34)", credentials: store, session: session, patience: patience)
        capture.onNotice = { [unowned self] in notices.append($0) }
    }

    func complete(_ index: Int, _ result: UploadResult) async {
        await capture.handle(session.finish(session.uploads[index], result))
    }

    deinit { try? FileManager.default.removeItem(at: folder) }
}

@MainActor @Test func aTypedNoteIsOneNoteCaptureWithThisMacsCredentialAndName() async throws {
    let h = Harness()
    await h.capture.note("!call the bank")
    let upload = try #require(h.session.uploads.first)
    let request = upload.request
    #expect(request.url?.absoluteString == "https://intake.example.com/capture")
    #expect(request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Id") == "test-id")
    #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Secret") == "test-secret")
    #expect(request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)
    #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
    #expect(field(upload.body, "note") == "!call the bank", "a leading ! is the owner's text, not a task marker")
    #expect(field(upload.body, "deviceName") == "Test Mac")
    #expect(field(upload.body, "deviceModel") == "Mac15,3")
    #expect(field(upload.body, "client") == "macos/1.2 (34)")
    #expect(field(upload.body, "capturedAt")?.range(of: #"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$"#, options: .regularExpression) != nil)
    for absent in ["audio", "text", "url", "file", "context"] { #expect(part(upload.body, absent) == nil) }
    #expect(h.notices.isEmpty, "nothing is said while it travels")
    await h.complete(0, json(202, #"{"status":"accepted","captureId":"abc"}"#))
    #expect(h.notices == [.sent])
}

@MainActor @Test func anAudioNoteIsSentAsItsRecordingAndKeptUntilTheServiceAccepts() async throws {
    let h = Harness()
    let identity = CaptureIdentity(capturedAt: Date(), device: h.capture.device, client: h.capture.clientLabel, context: nil)
    let recordings = h.capture.recorder.store
    let file = try await recordings.begin(identity, sampleRate: 48_000, channels: 1)
    let mono = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
    let tone = try #require(AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 48_000))
    tone.frameLength = 48_000
    for i in 0..<48_000 { tone.floatChannelData![0][i] = Float(sin(2 * Double.pi * 440 * Double(i) / 48_000) * 0.4) }
    file.append(tone)
    try await recordings.finish(identity.id, file: file)

    await h.capture.handOver(watching: identity.sequenceKey)
    let upload = try #require(h.session.uploads.first)
    #expect(upload.request.url?.absoluteString == "https://intake.example.com/capture")
    #expect(upload.request.value(forHTTPHeaderField: "CF-Access-Client-Id") == "test-id")
    #expect(upload.request.value(forHTTPHeaderField: "CF-Access-Client-Secret") == "test-secret")
    let audio = try #require(part(upload.body, "audio"))
    #expect(audio.headers.contains(#"filename="Capture.m4a""#) && audio.headers.contains("Content-Type: audio/mp4"))
    #expect(audio.value.count > 1000)
    #expect(field(upload.body, "capturedAt") == identity.capturedAt)
    #expect(field(upload.body, "deviceName") == "Test Mac")
    #expect(field(upload.body, "deviceModel") == "Mac15,3")
    #expect(field(upload.body, "client") == "macos/1.2 (34)")
    for absent in ["note", "text"] { #expect(part(upload.body, absent) == nil) }

    // Until the service answers, the recording is in the queue and nowhere else.
    #expect(await recordings.list().isEmpty)
    let queue = h.folder.appendingPathComponent("capture-queue")
    #expect(FileManager.default.fileExists(atPath: queue.appendingPathComponent(identity.sequenceKey + ".payload").path))
    await h.complete(0, json(500, #"{"error":"busy"}"#))
    #expect(h.notices == [.waiting("busy (HTTP 500)")])
    #expect(FileManager.default.fileExists(atPath: queue.appendingPathComponent(identity.sequenceKey + ".payload").path),
            "a recording the service has not accepted stays")
}

@MainActor @Test func withoutEnrollmentANoteIsSavedAndTheOwnerIsSentToSettings() async throws {
    let h = Harness(nil)
    await h.capture.note("Buy stamps")
    #expect(h.session.uploads.isEmpty)
    #expect(h.notices == [.notEnrolled])
    #expect(CaptureNotice.notEnrolled.text.contains("Settings"))
    #expect(CaptureNotice.notEnrolled.text.hasPrefix("Saved"))

    // Enrolling sends what was waiting, to the code's host.
    let credential = try await h.capture.enroll(code: code)
    #expect(credential.device == "test-mac" && credential.host == "intake.example.com")
    #expect(h.session.uploads.count == 1)
    #expect(h.session.uploads.first?.request.url?.host() == "intake.example.com")
    #expect(field(h.session.uploads[0].body, "note") == "Buy stamps")
}

@MainActor @Test func enrollmentKeepsOnlyAValidCodeAndCanBeRemoved() async throws {
    let h = Harness(nil)
    await #expect(throws: EnrollmentPayload.Failure.unreadable) { try await h.capture.enroll(code: "not a code") }
    let evil = code.replacingOccurrences(of: "intake.example.com", with: "intake.example.com/evil")
    await #expect(throws: EnrollmentPayload.Failure.invalidHost("intake.example.com/evil")) { try await h.capture.enroll(code: evil) }
    #expect(h.store.load() == nil && h.capture.credential == nil)

    try await h.capture.enroll(code: "  \(code)\n")
    #expect(h.store.load() == enrolled)
    #expect(h.capture.credential?.captureURL?.absoluteString == "https://intake.example.com/capture")

    try h.capture.unenroll()
    #expect(h.store.load() == nil && h.capture.credential == nil)
    await h.capture.note("after removal")
    #expect(h.notices == [.notEnrolled] && h.session.uploads.isEmpty)
}

@MainActor @Test func refusalsAndDelaysAreSaidInPlainWords() async throws {
    let h = Harness()
    await h.capture.note("too long")
    await h.capture.note("refused credential")
    await h.capture.note("offline")
    await h.complete(0, json(400, #"{"error":"note_too_long","message":"The note is too long."}"#))
    await h.complete(1, json(403, "{}"))
    await h.complete(2, .failed("The Internet connection appears to be offline."))
    #expect(h.notices == [.rejected("The note is too long."), .credentialRefused, .waiting("The Internet connection appears to be offline.")])
    #expect(h.notices.map(\.text) == [
        "Not sent: The note is too long.",
        "Saved, not sent: credential refused. Enroll again in Settings…",
        "Saved on this Mac, not sent yet. It will retry.",
    ])
    #expect(h.notices.allSatisfy(\.isProblem) && !CaptureNotice.sent.isProblem)
}

@MainActor @Test func aNoteWithNoAnswerYetSaysItWillRetry() async throws {
    let h = Harness(patience: .milliseconds(20))
    await h.capture.note("on its way")
    try await Task.sleep(for: .milliseconds(300))
    #expect(h.notices == [.waiting(nil)])
    #expect(CaptureNotice.waiting(nil).text == "Saved on this Mac, still sending. It will keep trying.")
    await h.complete(0, json(202, #"{"status":"accepted"}"#))
    #expect(h.notices == [.waiting(nil)], "one notice per capture")
}

@Test func theRecordShortcutIsUnsetUntilRecordedAndRefusesTheAppsOwnKeys() throws {
    let suite = "CaptureTests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let shortcut = RecordShortcut(defaults: defaults)
    #expect(shortcut.current == nil)

    let record = KeyCombo(keyCode: UInt32(kVK_ANSI_R), modifiers: UInt32(controlKey | optionKey), key: "R")
    try shortcut.set(record)
    #expect(RecordShortcut(defaults: defaults).current == record, "persisted")
    #expect(record.title == "⌃⌥R")

    #expect(throws: RecordShortcut.Problem.inUse(.capture)) {
        try shortcut.set(KeyCombo(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey), key: " "))
    }
    #expect(throws: RecordShortcut.Problem.inUse(.tags)) {
        try shortcut.set(KeyCombo(keyCode: UInt32(kVK_ANSI_T), modifiers: UInt32(optionKey | controlKey), key: "t"))
    }
    #expect(throws: RecordShortcut.Problem.needsModifier) {
        try shortcut.set(KeyCombo(keyCode: UInt32(kVK_ANSI_R), modifiers: UInt32(shiftKey), key: "R"))
    }
    #expect(shortcut.current == record, "a refused combination changes nothing")
    #expect(RecordShortcut.Problem.inUse(.capture).text == "⌥Space is already a HumanwareOS shortcut.")

    try shortcut.set(nil)
    #expect(RecordShortcut(defaults: defaults).current == nil)
}

@Test func theMacNamesItselfAsAnApp() {
    #expect(MacCapture.clientLabel(info: ["CFBundleShortVersionString": "0.2.9", "CFBundleVersion": "11"]) == "macos/0.2.9 (11)")
    let mac = MacCapture.thisMac()
    #expect(!mac.name.isEmpty && mac.model.lowercased().contains("mac"), "capture intake shows a Mac model as a laptop")
}
