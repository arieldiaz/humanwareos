import AVFAudio
import Foundation
import SyntheticAudio
import Testing
@testable import HumanwareKit

/// Pitch of a tone file between two moments, from zero crossings.
private func pitch(_ url: URL, from start: Double, to end: Double) throws -> Double {
    let file = try AVAudioFile(forReading: url)
    let rate = file.processingFormat.sampleRate
    file.framePosition = AVAudioFramePosition(start * rate)
    let count = AVAudioFrameCount((end - start) * rate)
    let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count)!
    try file.read(into: buffer, frameCount: count)
    let samples = buffer.floatChannelData![0]
    var crossings = 0
    for i in 1..<Int(buffer.frameLength) where (samples[i - 1] < 0) != (samples[i] < 0) { crossings += 1 }
    return Double(crossings) / 2 / (Double(buffer.frameLength) / rate)
}

@Test(arguments: CueTone.allCases)
func cueTonesAreShortValidWavFilesThatRiseFallOrStayLow(tone: CueTone) throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("tone-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: url) }
    try tone.wav.write(to: url)
    let file = try AVAudioFile(forReading: url)
    let seconds = Double(file.length) / file.fileFormat.sampleRate
    #expect(abs(seconds - tone.duration) < 0.001 && seconds < 0.5)
    let first = try pitch(url, from: 0.01, to: 0.08), last = try pitch(url, from: tone.duration - 0.1, to: tone.duration - 0.01)
    switch tone {
    case .started: #expect(first < 700 && last > 950)
    case .saved: #expect(first > 950 && last < 700)
    case .failed: #expect(first < 350 && last < 350)
    }
}

@Test func reportNamesEachFailedStepTheConditionsAndWhatWasSaved() {
    let start = HandsFreeReport.Conditions(inputs: ["BluetoothHFP \"AirPods Pro\""], outputs: ["BluetoothHFP \"AirPods Pro\""],
                                           protectedDataAvailable: false, liveActivitiesEnabled: true)
    var report = HandsFreeReport(startedAt: Date(timeIntervalSince1970: 1_797_270_734), os: "Version 27.2 (Build 24C1)",
                                 app: "ios/0.2.9 (20261214)", atStart: start)
    report.recording = "001797270734000-abc"
    report.faults = [
        .init(step: "Starting the Live Activity (recording went on without it)",
              error: NSError(domain: "com.apple.ActivityKit.ActivityAuthorizationError", code: 6,
                             userInfo: [NSLocalizedDescriptionKey: "Target is not foreground"])),
        .init(step: "Recording ended interrupted", message: "The microphone changed, so recording stopped."),
    ]
    report.microphone = "BluetoothHFP \"AirPods Pro\", 16000 Hz, 1 channel"
    report.savedSeconds = 41.26
    report.interruption = "The microphone changed, so recording stopped."
    let now = HandsFreeReport.Conditions(inputs: ["MicrophoneBuiltIn \"iPhone Microphone\""], outputs: ["Speaker \"Speaker\""],
                                         protectedDataAvailable: false, liveActivitiesEnabled: true)
    let text = report.text(now: now)
    #expect(text.contains("Failed step 1: Starting the Live Activity (recording went on without it)"))
    #expect(text.contains("  error: com.apple.ActivityKit.ActivityAuthorizationError 6: Target is not foreground"))
    #expect(text.contains("Failed step 2: Recording ended interrupted\n  detail: The microphone changed, so recording stopped."))
    #expect(text.contains("iOS: Version 27.2 (Build 24C1)") && text.contains("App: ios/0.2.9 (20261214)"))
    #expect(text.contains("At start, input: BluetoothHFP \"AirPods Pro\""))
    #expect(text.contains("At report, output: Speaker \"Speaker\""))
    #expect(text.contains("At start, protected data available: no (device locked)"))
    #expect(text.contains("At start, Live Activities enabled: yes"))
    #expect(text.contains("Recording saved: 41.3 s"))
    // Round-trips, so a report outlives the process that started it.
    let decoded = try? JSONDecoder().decode(HandsFreeReport.self, from: JSONEncoder().encode(report))
    #expect(decoded == report)
}

/// The first reports from a phone could not say whether the app was in front,
/// whether this start launched it, what else was playing, or which session
/// was asked for; a refused start is read from exactly those.
@Test func reportSaysWhereTheAppWasWhatElsePlayedAndWhichSessionWasAskedFor() throws {
    let start = HandsFreeReport.Conditions(inputs: [], outputs: ["Speaker \"Speaker\""], protectedDataAvailable: true,
                                           liveActivitiesEnabled: true, app: "background", otherAudio: true)
    var report = HandsFreeReport(startedAt: Date(timeIntervalSince1970: 1_797_529_045), os: "Version 27.2.1 (Build 24B156)",
                                 app: "ios/0.2.10 (20261217)", atStart: start)
    report.processAge = 0.31
    report.session = "mixes with other audio"
    report.faults = [.init(step: "Starting the recorder",
                           error: NSError(domain: NSOSStatusErrorDomain, code: 560_557_684,
                                          userInfo: [NSLocalizedDescriptionKey: "Session activation failed"]))]
    var now = start
    now.app = "inactive"
    now.otherAudio = false
    let text = report.text(now: now)
    #expect(text.contains("  error: NSOSStatusErrorDomain 560557684: Session activation failed"))
    #expect(text.contains("App process age at start: 0.3 s"))
    #expect(text.contains("Audio session: mixes with other audio"))
    #expect(text.contains("At start, app: background") && text.contains("At start, other audio playing: yes"))
    #expect(text.contains("At report, app: inactive") && text.contains("At report, other audio playing: no"))
    #expect(try JSONDecoder().decode(HandsFreeReport.self, from: JSONEncoder().encode(report)) == report)
    // A report an earlier build left for the next launch has none of these, and still reads.
    let earlier = Data(#"{"startedAt":0,"os":"o","app":"a","faults":[],"atStart":{"inputs":[],"outputs":[],"protectedDataAvailable":true,"liveActivitiesEnabled":true}}"#.utf8)
    let old = try JSONDecoder().decode(HandsFreeReport.self, from: earlier)
    #expect(old.session == nil && old.atStart.app == nil)
    #expect(!old.text(now: nil).contains("Audio session") && !old.text(now: nil).contains("app:"))
}

@Test func siriHearsOneSentence() {
    #expect(HandsFreeReport.sentence("Recording didn't start: The operation couldn’t be completed. (OSStatus error 561017449.)")
            == "Recording didn't start: The operation couldn’t be completed.")
    #expect(HandsFreeReport.sentence("Recording didn't start: No microphone is available.") == "Recording didn't start: No microphone is available.")
    #expect(HandsFreeReport.sentence("  ") == "Recording didn't start.")
}

/// The Watch: no lock state or Live Activities to report, its own name for
/// the system, and the route once the microphone runs, which says whether
/// the AirPods were the microphone and where the tones played.
@Test func aWatchReportNamesWatchOSAndTheRouteWhileRecording() {
    let start = HandsFreeReport.Conditions(inputs: [], outputs: ["BluetoothA2DPOutput \"AirPods Pro\""], app: "inactive")
    var report = HandsFreeReport(startedAt: Date(timeIntervalSince1970: 1_797_529_045), platform: "watchOS",
                                 os: "Version 27.2 (Build 23S300)", app: "watchos/0.2.12 (20261217)", atStart: start)
    let watchMic = AudioInput(portType: "MicrophoneBuiltIn", name: "Microphone", sampleRate: 48_000, channels: 1)
    let route = HandsFreeReport.Conditions(inputs: ["MicrophoneBuiltIn \"Microphone\""], outputs: ["Speaker \"Speaker\""], app: "active")
    report.started(input: watchMic, setupFallback: "AirPods Pro connected, but no headset microphone was offered (offered: none); used the Watch's microphone.",
                   route: route)
    let text = report.text(now: nil)
    #expect(text.contains("watchOS: Version 27.2 (Build 23S300)") && !text.contains("iOS:"))
    #expect(!text.contains("protected data") && !text.contains("Live Activities"))
    #expect(text.contains("While recording, input: MicrophoneBuiltIn \"Microphone\""))
    #expect(text.contains("While recording, output: Speaker \"Speaker\""))
    #expect(text.contains("Microphone: MicrophoneBuiltIn \"Microphone\", 48000 Hz, 1 channel"))
    #expect(text.contains("Failed step 1: Recording from the headset microphone"))
    #expect(text.contains("Microphone setup: AirPods Pro connected, but no headset microphone was offered"))
    #expect(try! JSONDecoder().decode(HandsFreeReport.self, from: JSONEncoder().encode(report)) == report)
}

/// Sent only when something went wrong: an interruption, or a headset that was not used.
@Test func aHandsFreeRecordingReportsOnlyWhatWentWrong() {
    let start = HandsFreeReport.Conditions(inputs: [], outputs: [])
    let report = HandsFreeReport(startedAt: baseDate, platform: "watchOS", os: "o", app: "a", atStart: start)
    let identity = CaptureIdentity(capturedAt: baseDate, device: watchDevice, client: watchClient, context: nil)
    var saved = RecordingManifest(identity: identity, state: .saved)
    saved.duration = 74
    var interrupted = saved
    interrupted.state = .interrupted
    interrupted.interruption = "The microphone stopped."
    let airPods = AudioInput(portType: "BluetoothHFP", name: "AirPods Pro", sampleRate: 16_000, channels: 1)

    var clean = report
    clean.started(input: airPods, setupFallback: nil, route: nil)
    #expect(clean.faults.isEmpty && clean.microphone == "BluetoothHFP \"AirPods Pro\", 16000 Hz, 1 channel")
    #expect(clean.ended(saved, endDetail: nil) == nil)

    let cut = try! #require(clean.ended(interrupted, endDetail: "AVAudioEngine stopped running"))
    #expect(cut.faults.map(\.step) == ["Recording ended interrupted"])
    #expect(cut.savedSeconds == 74 && cut.interruption == "The microphone stopped." && cut.endDetail == "AVAudioEngine stopped running")

    var fellBack = report
    fellBack.started(input: nil, setupFallback: "Headset microphone setup failed (x 1: y); used the Watch's microphone.", route: nil)
    #expect(fellBack.ended(saved, endDetail: nil)?.savedSeconds == 74)

    var failed = report
    failed.recording = "key"
    failed.failedToStart(VoiceRecorder.Failure.microphoneDenied, setupFallback: nil)
    #expect(failed.recording == nil && failed.faults.map(\.step) == ["Starting the recorder"])
}

/// A process that ends mid-recording leaves its report; the next launch
/// takes it once and sends it with what recovery saved.
@Test func aKeptReportIsTakenOnceAndCompletedWithWhatRecoverySaved() async throws {
    let defaults = try #require(UserDefaults(suiteName: "handsfree-\(UUID().uuidString)"))
    let f = RecordingFixture(); defer { f.cleanup() }
    let (identity, _) = try await f.record(3, tone: SyntheticTone(), stop: false)
    var report = HandsFreeReport(startedAt: baseDate, platform: "watchOS", os: "o", app: "a",
                                 atStart: .init(inputs: [], outputs: []))
    report.recording = identity.sequenceKey
    HandsFreeReport.keep(report, in: defaults)

    // The next launch, a new process: recovery first, then the report.
    let relaunched = RecordingStore(directory: f.store.directory)
    _ = await relaunched.reconcile(into: f.queue, device: testDevice, client: "c")
    let recovered = try #require(await f.queue.record(sequenceKey: identity.sequenceKey)?.recording)
    let kept = try #require(HandsFreeReport.takeKept(from: defaults))
    #expect(HandsFreeReport.takeKept(from: defaults) == nil)
    let sent = await kept.orphaned(queue: f.queue, recordings: relaunched)
    #expect(sent.faults.last?.step.hasPrefix("The app's process ended while recording (watchOS ended it") == true)
    #expect(sent.savedSeconds == recovered.duration && (sent.savedSeconds ?? 0) > 0)
    #expect(sent.interruption == recovered.interruption && sent.interruption != nil)

    HandsFreeReport.keep(report, in: defaults)
    HandsFreeReport.keep(nil, in: defaults)
    #expect(HandsFreeReport.takeKept(from: defaults) == nil)
}

/// AirPods connected to the Watch but not offered as a microphone: the note says so, with what was offered.
@Test func aConnectedHeadsetThatIsNotOfferedIsNamed() {
    #expect(VoiceRecorder.headsetNotOffered(offered: ["MicrophoneBuiltIn \"Microphone\""], bluetoothOutputs: []) == nil)
    let why = VoiceRecorder.headsetNotOffered(offered: ["MicrophoneBuiltIn \"Microphone\""],
                                              bluetoothOutputs: ["BluetoothA2DPOutput \"AirPods Pro\""])
    #expect(why?.hasPrefix("BluetoothA2DPOutput \"AirPods Pro\" connected, but no headset microphone was offered") == true)
    #expect(why?.contains("(offered: MicrophoneBuiltIn \"Microphone\")") == true)
}

/// The three starts Siri ran on a phone with 0.2.13 left notes that named one
/// refusal and nothing about what ran them. The note now carries what ran the
/// start, every try at the audio session with its time, when the intent
/// returned without a recording, and whether the failure tone was heard.
@Test func reportListsEveryTryAtTheAudioSessionAndWhatRanTheStart() {
    let refusal = NSError(domain: NSOSStatusErrorDomain, code: 561_015_905)
    var report = HandsFreeReport(startedAt: baseDate, os: "o", app: "a", atStart: .init(inputs: [], outputs: []))
    report.startedBy = "Siri, voice only"
    report.sessionTries = [
        SessionTry(after: 0.021, setup: "headset microphone, mixing", error: refusal),
        SessionTry(after: 0.034, setup: "built-in microphones, mixing", error: refusal),
        SessionTry(after: 3.2, setup: "headset microphone, mixing", error: refusal),
    ]
    report.returnedWithout = 2.61
    report.failedToStart(refusal, setupFallback: nil)
    report.failureTone = "not played (playback session: NSOSStatusErrorDomain 561015905)"
    #expect(!report.startedAfterFailedTry)
    let text = report.text(now: nil)
    #expect(text.contains("Started by: Siri, voice only"))
    #expect(text.contains("""
        Audio session tries, in seconds after the start was asked for:
          +0.02 s headset microphone, mixing: NSOSStatusErrorDomain 561015905
          +0.03 s built-in microphones, mixing: NSOSStatusErrorDomain 561015905
          +3.20 s headset microphone, mixing: NSOSStatusErrorDomain 561015905
          the intent returned at +2.61 s with no recording yet; later tries ran after it
        """))
    #expect(text.contains("Failure tone: not played (playback session: NSOSStatusErrorDomain 561015905)"))
    #expect(!text.contains("Nothing failed"))
}

/// A start that got its session only at a later try is reported once its
/// recording ends, though nothing failed: that is how a phone says whether
/// trying again is what made Siri's start record. A start that got it at
/// once still leaves no note.
@Test func aStartThatNeededAnotherTryIsReportedAndOneThatDidNotIsNot() throws {
    let refusal = NSError(domain: NSOSStatusErrorDomain, code: 561_015_905)
    let saved = RecordingManifest(identity: CaptureIdentity(capturedAt: baseDate, device: testDevice, client: "c", context: nil),
                                  state: .saved, duration: 4)
    var report = HandsFreeReport(startedAt: baseDate, os: "o", app: "a", atStart: .init(inputs: [], outputs: []))
    report.sessionTries = [SessionTry(after: 0.02, setup: "headset microphone, mixing")]
    #expect(!report.startedAfterFailedTry && report.ended(saved, endDetail: nil) == nil)

    report.sessionTries = [
        SessionTry(after: 0.02, setup: "headset microphone, mixing", error: refusal),
        SessionTry(after: 0.03, setup: "built-in microphones, mixing", error: refusal),
        SessionTry(after: 0.29, setup: "headset microphone, mixing"),
    ]
    #expect(report.startedAfterFailedTry)
    let sent = try #require(report.ended(saved, endDetail: nil))
    let text = sent.text(now: nil)
    #expect(text.contains("Nothing failed: recording started after an earlier try failed"))
    #expect(text.contains("  +0.29 s headset microphone, mixing: activated") && text.contains("Recording saved: 4.0 s"))
    #expect(!text.contains("Failed step"))
    // A report an earlier build kept has none of this and still reads.
    let kept = try JSONDecoder().decode(HandsFreeReport.self, from: Data(#"{"startedAt":0,"os":"o","app":"a","atStart":{"inputs":[],"outputs":[]},"faults":[]}"#.utf8))
    #expect(kept.sessionTries == nil && !kept.startedAfterFailedTry)
}

/// 2026-12-20, build 0.2.17, a start from the widget with the app in the
/// background: the headset was offered and not routed, the built-in
/// microphones activated, and the recorder failed with 'what'. The note named
/// the failed step but not what the route held after the activation, and the
/// recorder failure was not among the tries.
@Test func theNoteSaysWhatInputEachActivationHadAndTimesTheRecorderFailure() throws {
    let notRouted = CocoaError(.featureUnsupported)
    let what = NSError(domain: "com.apple.coreaudio.avfaudio", code: 2_003_329_396)
    var report = HandsFreeReport(startedAt: baseDate, os: "o", app: "a", atStart: .init(inputs: [], outputs: []))
    report.sessionTries = [
        SessionTry(after: 0.03, setup: "headset microphone, mixing", error: notRouted),
        SessionTry(after: 0.20, setup: "built-in microphones, mixing", input: "none"),
        SessionTry(after: 0.21, setup: "recorder", error: what),
        SessionTry(after: 0.46, setup: "built-in microphones, mixing", input: "MicrophoneBuiltIn \"iPhone Microphone\""),
        SessionTry(after: 0.47, setup: "recorder", failure: "no usable input format (0 Hz, 0 channels)"),
    ]
    let text = report.text(now: nil)
    #expect(text.contains("""
        Audio session tries, in seconds after the start was asked for:
          +0.03 s headset microphone, mixing: NSCocoaErrorDomain 3328
          +0.20 s built-in microphones, mixing: activated, input: none
          +0.21 s recorder: com.apple.coreaudio.avfaudio 2003329396
          +0.46 s built-in microphones, mixing: activated, input: MicrophoneBuiltIn "iPhone Microphone"
          +0.47 s recorder: no usable input format (0 Hz, 0 channels)
        """))
    // A recorder failure counts as a failed try: a start that recorded after one sends its note.
    report.sessionTries = Array(report.sessionTries!.prefix(4))
    #expect(report.startedAfterFailedTry)
    let saved = RecordingManifest(identity: CaptureIdentity(capturedAt: baseDate, device: testDevice, client: "c", context: nil),
                                  state: .saved, duration: 4)
    let sent = try #require(report.ended(saved, endDetail: nil))
    #expect(sent.text(now: nil).contains("Nothing failed: recording started after an earlier try failed"))
    // Tries an earlier build kept, with no input, read and print as before.
    let old = try JSONDecoder().decode(SessionTry.self, from: Data(#"{"after":0.5,"setup":"headset microphone, mixing"}"#.utf8))
    #expect(old.input == nil && old.result == "activated")
    let oldReport = try JSONDecoder().decode(HandsFreeReport.self, from: Data(#"{"startedAt":0,"os":"o","app":"a","atStart":{"inputs":[],"outputs":[]},"faults":[],"sessionTries":[{"after":0.1,"setup":"s","error":"E 1"}]}"#.utf8))
    #expect(oldReport.sessionTries == [SessionTry(after: 0.1, setup: "s", failure: "E 1")])
    // And a report this build keeps round-trips.
    let again = try JSONDecoder().decode(HandsFreeReport.self, from: JSONEncoder().encode(report))
    #expect(again.sessionTries == report.sessionTries)
}

/// Only a headset the system offered and did not route (our own guard, a
/// CocoaError) makes later tries skip it. One the audio system refused is
/// asked for again: Siri's starts with AirPods in depend on it.
@Test func onlyAHeadsetThatWasNotRoutedIsSkipped() {
    #expect(VoiceRecorder.isHeadsetNotRouted(CocoaError(.featureUnsupported, userInfo: [NSLocalizedDescriptionKey: "the system did not route"])))
    for code in [561_015_905, 560_557_684, 2_003_329_396] {
        #expect(!VoiceRecorder.isHeadsetNotRouted(NSError(domain: NSOSStatusErrorDomain, code: code)))
        #expect(!VoiceRecorder.isHeadsetNotRouted(NSError(domain: "com.apple.coreaudio.avfaudio", code: code)))
    }
    #expect(!VoiceRecorder.isHeadsetNotRouted(NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileNoSuchFile.rawValue)))
}

@Suite struct SessionRetryTests {
    struct Refused: Error, Equatable { let n: Int }

    /// The audio system refuses twice and grants the third try: the start
    /// waits before each further try and gets its session.
    @MainActor @Test func aRefusedSessionIsTriedAgainUntilItIsGranted() async throws {
        var calls = 0
        let started = ContinuousClock.now
        let value = try await VoiceRecorder.retrying(after: [.milliseconds(40), .milliseconds(40), .milliseconds(40)]) {
            calls += 1
            if calls < 3 { throw Refused(n: calls) }
            return "granted"
        }
        #expect(value == "granted" && calls == 3)
        #expect(ContinuousClock.now - started >= .milliseconds(80))
    }

    /// Still refused when the waits are used up: the last refusal is the error. With no waits, one try.
    @MainActor @Test func aSessionRefusedToTheEndThrowsTheLastRefusal() async {
        var calls = 0
        await #expect(throws: Refused(n: 3)) {
            try await VoiceRecorder.retrying(after: [.milliseconds(5), .milliseconds(5)]) { calls += 1; throw Refused(n: calls) }
        }
        calls = 0
        await #expect(throws: Refused(n: 1)) {
            try await VoiceRecorder.retrying(after: []) { calls += 1; throw Refused(n: calls) }
        }
    }

    /// Stop during a start cancels it: the waits end instead of running out.
    /// Uncancelled, the first wait alone is five minutes; the bound is loose
    /// because a loaded machine can hold the main actor for seconds.
    @MainActor @Test func cancellingEndsTheWaits() async {
        let started = ContinuousClock.now
        let task = Task { @MainActor in
            try await VoiceRecorder.retrying(after: [.seconds(300), .seconds(300)]) { throw Refused(n: 0) }
        }
        try? await Task.sleep(for: .milliseconds(30))
        task.cancel()
        let result = await task.result
        #expect(throws: Refused(n: 0)) { try result.get() }
        #expect(ContinuousClock.now - started < .seconds(120))
    }

    /// A failure no later try can get past (storage) ends the start at once,
    /// whatever waits are left; one the audio system causes is tried again.
    @MainActor @Test func aFailureNoLaterTryCanGetPastIsNotRetried() async {
        var calls = 0
        await #expect(throws: Refused(n: 1)) {
            try await VoiceRecorder.retrying(after: [.milliseconds(5), .milliseconds(5)], if: { _ in false }) { calls += 1; throw Refused(n: calls) }
        }
        #expect(calls == 1)
        calls = 0
        await #expect(throws: Refused(n: 3)) {
            try await VoiceRecorder.retrying(after: [.milliseconds(5), .milliseconds(5)], if: { _ in true }) { calls += 1; throw Refused(n: calls) }
        }
        #expect(calls == 3)
    }

    /// A try that fails after the session activated is tried again on the
    /// same schedule: an asynchronous try (the recorder's) that fails twice
    /// and then runs, three tries in all, never more than the waits allow.
    @MainActor @Test func aTryThatNeedsToAwaitIsTriedAgainOnTheSameSchedule() async throws {
        var calls = 0
        let value = try await VoiceRecorder.retrying(after: [.milliseconds(5), .milliseconds(5)]) {
            calls += 1
            try await Task.sleep(for: .milliseconds(1))
            if calls < 3 { throw Refused(n: calls) }
            return "running"
        }
        #expect(value == "running" && calls == 3)
        calls = 0
        await #expect(throws: Refused(n: 3)) {
            try await VoiceRecorder.retrying(after: [.milliseconds(5), .milliseconds(5)]) { calls += 1; throw Refused(n: calls) }
        }
        #expect(calls == 3)
    }
}
