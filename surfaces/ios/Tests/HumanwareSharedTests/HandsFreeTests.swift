import AVFAudio
import Foundation
import Testing
@testable import HumanwareShared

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
