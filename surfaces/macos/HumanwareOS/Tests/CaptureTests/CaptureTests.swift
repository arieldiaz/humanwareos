import AVFAudio
import Carbon.HIToolbox
import CryptoKit
import Foundation
import HumanwareKit
import Testing
@testable import Capture

// Neutral fixtures only: example hosts, a made-up Mac, throwaway keys. Nothing here touches the network.
private let key = try! DeviceKey.generate(secureEnclave: false)
private let paired = PairedDevice(deviceId: "0123456789abcdef0123456789abcdef", captureURL: URL(string: "https://intake.example.com/device/capture")!,
                                  pairedWith: "os.example.com", name: "Test Mac", key: key)
private let ticket = String(repeating: "t", count: 43)
private let link = URL(string: "humanwareos-mac://pair?url=https%3A%2F%2Fos.example.com%2Fvoice-intake%2Fdevices%2Fpair&capture=https%3A%2F%2Fintake.example.com%2Fdevice%2Fcapture&ticket=\(ticket)")!

/// The private domain's pairing endpoint, faked: it counts calls and pairs as `deviceId`.
private final class FakePairing: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var calls = 0
    var transport: PairingTransport {
        { [self] request in
            lock.withLock { calls += 1 }
            let body = try JSONSerialization.data(withJSONObject: ["deviceId": "fedcba9876543210fedcba9876543210", "captureUrl": "https://intake.example.com/device/capture"])
            return (body, HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!)
        }
    }
}

/// Checks an upload's signature the way the service does.
private func signatureVerifies(_ upload: URLRequest, _ body: Data, key: DeviceKey) throws -> Bool {
    let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
    guard upload.value(forHTTPHeaderField: DeviceSignature.digestHeader) == digest,
          let deviceId = upload.value(forHTTPHeaderField: DeviceSignature.deviceHeader),
          let signature = upload.value(forHTTPHeaderField: DeviceSignature.signatureHeader).flatMap({ Data(base64Encoded: $0) }),
          let publicKey = Data(base64Encoded: try key.publicKey()) else { return false }
    let canonical = DeviceSignature.canonical(method: "POST", path: "/device/capture", deviceId: deviceId,
                                              contentType: upload.value(forHTTPHeaderField: "Content-Type") ?? "", digest: digest)
    return try P256.Signing.PublicKey(derRepresentation: publicKey)
        .isValidSignature(P256.Signing.ECDSASignature(derRepresentation: signature), for: Data(canonical.utf8))
}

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
    let store: MemoryPairingStore
    let service = FakePairing()
    let capture: MacCapture
    var notices: [CaptureNotice] = []
    let keys = Counter()

    final class Counter: @unchecked Sendable { var count = 0 }

    init(_ device: PairedDevice? = paired, patience: Duration = .seconds(60)) {
        store = MemoryPairingStore(device)
        let keys = keys
        capture = MacCapture(directory: folder, device: CaptureDevice(name: "Test Mac", model: "Mac15,3"),
                             clientLabel: "macos/1.2 (34)", pairing: store, session: session, patience: patience,
                             transport: service.transport, makeKey: { keys.count += 1; return key })
        capture.onNotice = { [unowned self] in notices.append($0) }
    }

    func complete(_ index: Int, _ result: UploadResult) async {
        await capture.handle(session.finish(session.uploads[index], result))
    }

    deinit { try? FileManager.default.removeItem(at: folder) }
}

@MainActor @Test func aTypedNoteIsOneNoteCaptureSignedWithThisMacsKey() async throws {
    let h = Harness()
    await h.capture.note("!call the bank")
    let upload = try #require(h.session.uploads.first)
    let request = upload.request
    #expect(request.url?.absoluteString == "https://intake.example.com/device/capture")
    #expect(request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: DeviceSignature.deviceHeader) == paired.deviceId)
    #expect(try signatureVerifies(request, upload.body, key: key))
    #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Id") == nil)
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
    #expect(upload.request.url?.absoluteString == "https://intake.example.com/device/capture")
    #expect(try signatureVerifies(upload.request, upload.body, key: key))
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

@MainActor @Test func unpairedANoteIsSavedAndPairingSendsIt() async throws {
    let h = Harness(nil)
    await h.capture.note("Buy stamps")
    #expect(h.session.uploads.isEmpty)
    #expect(h.notices == [.notPaired])
    #expect(CaptureNotice.notPaired.text.contains("Devices page"))
    #expect(CaptureNotice.notPaired.text.hasPrefix("Saved"))

    // Pairing sends what was waiting, signed, to the address the private domain returned.
    var asked: [PairingQuestion] = []
    let device = try #require(try await h.capture.pair(link) { asked.append($0); return true })
    #expect(asked == [PairingQuestion(origin: "os.example.com", captureHost: "intake.example.com", replacing: nil)])
    #expect(asked[0].title == "Pair this Mac with os.example.com?")
    #expect(asked[0].detail == "This Mac’s notes and audio notes will be sent to intake.example.com, signed with a key Helm makes and keeps on this Mac. Pair only if you just clicked Add this Mac on your own private domain.")
    #expect(device.deviceId == "fedcba9876543210fedcba9876543210" && device.pairedWith == "os.example.com")
    #expect(h.store.load() == device && h.capture.paired == device)
    #expect(h.session.uploads.count == 1)
    #expect(h.session.uploads[0].request.url?.absoluteString == "https://intake.example.com/device/capture")
    #expect(h.session.uploads[0].request.value(forHTTPHeaderField: DeviceSignature.deviceHeader) == device.deviceId)
    #expect(field(h.session.uploads[0].body, "note") == "Buy stamps")
}

@MainActor @Test func aPairingLinkDoesNothingUntilTheOwnerConfirmsItsOrigin() async throws {
    let h = Harness(nil)
    #expect(try await h.capture.pair(link) { _ in false } == nil)
    #expect(h.service.calls == 0 && h.keys.count == 0 && h.store.load() == nil, "declined: no key, no request, nothing stored")

    let plain = URL(string: "humanwareos-mac://pair?url=http://os.example.com/p&capture=https://intake.example.com/device/capture&ticket=\(ticket)")!
    var asked = false
    await #expect(throws: PairingLink.Failure.notHTTPS) { try await h.capture.pair(plain) { _ in asked = true; return true } }
    let encoded = URL(string: "humanwareos-mac://pair?url=https%3A%2F%2Fos.example.com%250A.evil.test%2Fp&capture=https://intake.example.com/device/capture&ticket=\(ticket)")!
    await #expect(throws: PairingLink.Failure.invalidHost) { try await h.capture.pair(encoded) { _ in asked = true; return true } }
    #expect(!asked && h.service.calls == 0, "a link that is not https, or whose host is not plain, is refused without asking")

    // A second link while the owner is being asked is ignored, never queued behind the first.
    var nested: PairedDevice?? = .none
    _ = try await h.capture.pair(link) { _ in
        nested = try? await h.capture.pair(link) { _ in true }
        return false
    }
    #expect(nested == .some(nil) && h.service.calls == 0)
}

@MainActor @Test func replacingAPairingNamesBothAndDecliningKeepsIt() async throws {
    let h = Harness()
    var asked: PairingQuestion?
    #expect(try await h.capture.pair(link) { asked = $0; return false } == nil)
    #expect(asked?.replacing == paired)
    #expect(asked?.title == "Replace this Mac’s pairing with os.example.com?")
    #expect(asked?.detail == "This Mac’s notes and audio notes will be sent to intake.example.com, signed with a key Helm makes and keeps on this Mac. This replaces the pairing with os.example.com, which sends to intake.example.com. Pair only if you just clicked Add this Mac on your own private domain.")
    #expect(h.store.load() == paired && h.capture.paired == paired && h.service.calls == 0)
}

@MainActor @Test func unpairingForgetsTheKeyAndCapturesWait() async throws {
    let h = Harness()
    try h.capture.unpair()
    #expect(h.store.load() == nil && h.capture.paired == nil)
    await h.capture.note("after unpairing")
    #expect(h.notices == [.notPaired] && h.session.uploads.isEmpty)
}

@MainActor @Test func refusalsAndDelaysAreSaidInPlainWords() async throws {
    let h = Harness()
    await h.capture.note("too long")
    await h.capture.note("refused pairing")
    await h.capture.note("offline")
    await h.complete(0, json(400, #"{"error":"note_too_long","message":"The note is too long."}"#))
    await h.complete(1, json(403, "{}"))
    await h.complete(2, .failed("The Internet connection appears to be offline."))
    #expect(h.notices == [.rejected("The note is too long."), .pairingRefused, .waiting("The Internet connection appears to be offline.")])
    #expect(h.notices.map(\.text) == [
        "Not sent: The note is too long.",
        "Saved, not sent: this Mac’s pairing was refused. Pair it again from the Devices page.",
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
    #expect(RecordShortcut.Problem.inUse(.capture).text == "⌥Space is already a Helm shortcut.")

    try shortcut.set(nil)
    #expect(RecordShortcut(defaults: defaults).current == nil)
}

@Test func theMacNamesItselfAsAnApp() {
    #expect(MacCapture.clientLabel(info: ["CFBundleShortVersionString": "0.2.9", "CFBundleVersion": "11"]) == "macos/0.2.9 (11)")
    let mac = MacCapture.thisMac()
    #expect(!mac.name.isEmpty && mac.model.lowercased().contains("mac"), "capture intake shows a Mac model as a laptop")
}

@MainActor @Test func aPairingAnswerNamingAnotherCaptureAddressIsRefusedAndNothingIsStored() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CaptureTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = MemoryPairingStore()
    let capture = MacCapture(directory: folder, device: CaptureDevice(name: "Test Mac", model: "Mac15,3"), clientLabel: "macos/1.2 (34)",
                             pairing: store, session: FakeSession(), transport: { request in
                                 let body = try JSONSerialization.data(withJSONObject: ["deviceId": "fedcba9876543210fedcba9876543210", "captureUrl": "https://elsewhere.example.com/device/capture"])
                                 return (body, HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!)
                             }, makeKey: { key })
    await #expect(throws: PairingError.invalidResponse) { try await capture.pair(link) { _ in true } }
    #expect(store.load() == nil && capture.paired == nil)
}
