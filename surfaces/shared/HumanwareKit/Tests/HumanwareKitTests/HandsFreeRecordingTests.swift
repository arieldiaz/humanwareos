import AVFAudio
import Foundation
import SyntheticAudio
import Testing
@testable import HumanwareKit

/// Synthetic microphone audio at any rate and channel count: a tone standing
/// in for speech (syllables of 200 ms with 150 ms gaps), steady noise
/// standing in for a street, or digital silence. Deterministic.
struct MicrophoneFeed {
    let rate: Double
    let channels: Int
    /// RMS of the noise, about -35 dBFS: a street heard through a headset.
    var noise: Float = 0.018
    private var seed: UInt64 = 0x2545F4914F6CDD1D
    private(set) var frame: Int64 = 0

    init(rate: Double, channels: Int, noise: Float = 0.018) {
        self.rate = rate
        self.channels = channels
        self.noise = noise
    }

    var format: AVAudioFormat { AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels))! }

    enum Content { case speech, noise, silence }

    /// The next buffer of `count` frames (4096 by default, as the tap delivers).
    mutating func next(_ content: Content, count: Int = 4096) -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
        buffer.frameLength = AVAudioFrameCount(count)
        for i in 0..<count {
            let t = Double(frame + Int64(i)) / rate
            var value: Float = 0
            if content != .silence {
                seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
                value = (Float(seed % 10_000) / 10_000 - 0.5) * noise * 3.46 // uniform, RMS = noise
            }
            if content == .speech, t.truncatingRemainder(dividingBy: 0.35) < 0.2 {
                value += Float(sin(2 * .pi * 220 * t)) * 0.25
            }
            for channel in 0..<channels { buffer.floatChannelData![channel][i] = value }
        }
        frame += Int64(count)
        return buffer
    }

    /// Feeds `seconds` of `content` and returns the second (from the start of
    /// the feed) at which the detector first said stop, if it did.
    mutating func feed(_ content: Content, seconds: Double, into detector: inout SilenceDetector) -> Double? {
        let end = frame + Int64(seconds * rate)
        while frame < end {
            let count = Int(min(4096, end - frame))
            if detector.observe(next(content, count: count)) { return Double(frame) / rate }
        }
        return nil
    }
}

@Suite struct SilenceDetectorTests {
    @Test func limitIsOneMinute() {
        #expect(SilenceDetector.limit == 60)
    }

    /// Someone thinking between sentences, on a street: never stopped.
    @Test func speechWithFiftySecondGapsKeepsGoing() {
        var feed = MicrophoneFeed(rate: 16_000, channels: 1)
        var detector = SilenceDetector()
        for _ in 0..<5 {
            #expect(feed.feed(.speech, seconds: 3, into: &detector) == nil)
            #expect(feed.feed(.noise, seconds: 50, into: &detector) == nil)
        }
        #expect(feed.feed(.speech, seconds: 1, into: &detector) == nil)
        #expect(detector.silence < 1)
    }

    /// Speech over street noise, then only the street: stops a minute after the last word.
    @Test func aMinuteOfStreetNoiseAfterSpeechStops() {
        var feed = MicrophoneFeed(rate: 48_000, channels: 2)
        var detector = SilenceDetector()
        #expect(feed.feed(.noise, seconds: 5, into: &detector) == nil)
        #expect(feed.feed(.speech, seconds: 10, into: &detector) == nil)
        let stopped = feed.feed(.noise, seconds: 70, into: &detector)
        // The last word ends at most one syllable gap before the speech does.
        #expect(stopped.map { $0 >= 15 + 59.8 && $0 <= 15 + 60.2 } == true, "stopped at \(String(describing: stopped))")
    }

    /// Nothing said at all: stops at one minute.
    @Test func silenceFromTheStartStopsAtOneMinute() {
        var feed = MicrophoneFeed(rate: 16_000, channels: 1)
        var detector = SilenceDetector()
        #expect(feed.feed(.silence, seconds: 59.5, into: &detector) == nil)
        let stopped = feed.feed(.silence, seconds: 1, into: &detector)
        #expect(stopped.map { abs($0 - 60) < 0.3 } == true, "stopped at \(String(describing: stopped))")
    }

    /// Steady noise from the start is not speech once the floor has found it.
    @Test func steadyNoiseFromTheStartStopsWithinSecondsOfAMinute() {
        var feed = MicrophoneFeed(rate: 16_000, channels: 1)
        var detector = SilenceDetector()
        let stopped = feed.feed(.noise, seconds: 70, into: &detector)
        #expect(stopped.map { abs($0 - 60) < 0.3 } == true, "stopped at \(String(describing: stopped))")
    }
}

@Suite struct MicrophoneFormatTests {
    /// AirPods over Bluetooth HFP deliver 16 kHz mono; the built-in
    /// microphones 48 kHz stereo. Each is written as it arrives, kept whole,
    /// and encoded once to the same stereo 44.1 kHz AAC.
    @Test(arguments: [(16_000.0, 1), (48_000.0, 2)])
    func recordsAndEncodesWhatTheMicrophoneDelivers(rate: Double, channels: Int) async throws {
        let f = RecordingFixture(); defer { f.cleanup() }
        let identity = CaptureIdentity(capturedAt: baseDate, device: testDevice, client: "c", context: nil)
        let input = AudioInput(portType: "BluetoothHFP", name: "AirPods Pro", sampleRate: rate, channels: channels)
        let file = try await f.store.begin(identity, sampleRate: rate, channels: channels, input: input)
        try await f.store.markRecording(identity.id)
        var feed = MicrophoneFeed(rate: rate, channels: channels, noise: 0)
        let seconds = 4.0
        var written: Int64 = 0
        while written < Int64(seconds * rate) {
            let count = Int(min(4096, Int64(seconds * rate) - written))
            file.append(feed.next(.speech, count: count))
            written += Int64(count)
        }
        let saved = try #require(try await f.store.finish(identity.id, file: file))
        #expect(saved.duration == seconds && saved.input == input)
        let captured = try audioFormat(file.url)
        #expect(captured.channels == channels && captured.rate == rate && captured.seconds == seconds)

        #expect(await f.reconcile().isEmpty)
        let item = try #require(try await f.queue.pending().first)
        #expect(item.recording == RecordingSummary(duration: seconds, interruption: nil, microphone: "AirPods Pro"))
        let media = try #require(f.queue.payloadURL(item))
        let sent = try audioFormat(media)
        #expect(sent.channels == 2 && sent.rate == 44_100 && abs(sent.seconds - seconds) < 0.05)
        // Inside a syllable: the 220 Hz tone survives resampling on both channels.
        for channel in 0..<2 {
            let measured = try SyntheticTone.measuredFrequency(in: media, at: 1.4 + 0.02, channel: channel, window: 0.15)
            #expect(abs(measured - 220) < 10, "channel \(channel): \(measured) Hz")
        }
    }
}

@Suite struct MicrophoneChangeTests {
    /// A headset disconnecting changes the engine's configuration. The
    /// recording must end as interrupted and saved, never carry on from
    /// another microphone.
    @MainActor @Test func aMicrophoneChangeEndsTheRecordingInterruptedAndSaved() async throws {
        let f = RecordingFixture(); defer { f.cleanup() }
        let recorder = VoiceRecorder(store: f.store)
        var ended: [RecordingManifest] = []
        recorder.onEnd = { ended.append($0) }
        let identity = CaptureIdentity(capturedAt: baseDate, device: testDevice, client: "c", context: nil)
        let input = AudioInput(portType: "BluetoothHFP", name: "AirPods Pro", sampleRate: 16_000, channels: 1)
        let file = try await f.store.begin(identity, sampleRate: 16_000, channels: 1, input: input)
        try await f.store.markRecording(identity.id)
        var feed = MicrophoneFeed(rate: 16_000, channels: 1)
        for _ in 0..<8 { file.append(feed.next(.speech, count: 2000)) }
        let engine = try OfflineEngine()
        try engine.engine.start()
        recorder.run(identity, engine: engine.engine, file: file, input: input, silence: nil)
        #expect(recorder.isRecording && recorder.current?.input == input)

        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine.engine)
        // Saved when `onEnd` runs, after the recorder has already stopped showing it.
        for _ in 0..<300 where ended.isEmpty { try await Task.sleep(for: .milliseconds(10)) }

        #expect(!recorder.isRecording)
        #expect(!recorder.stoppedForSilence)
        let saved = try #require(ended.first)
        #expect(ended.count == 1)
        #expect(saved.state == .interrupted && saved.duration == 1 && saved.input == input)
        #expect(saved.interruption == "The microphone changed, so recording stopped.")
        #expect(recorder.endDetail?.hasPrefix(Notification.Name.AVAudioEngineConfigurationChange.rawValue) == true)
        // Nothing listens any more: a later change does not end anything twice.
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine.engine)
        try await Task.sleep(for: .milliseconds(50))
        #expect(ended.count == 1)
    }

    /// A recorder running on an engine that needs no microphone, with a second of speech saved.
    @MainActor private func recording(_ f: RecordingFixture, grace: Duration) async throws
        -> (VoiceRecorder, OfflineEngine, () -> [RecordingManifest]) {
        let recorder = VoiceRecorder(store: f.store)
        recorder.stopGrace = grace
        final class Ended { var all: [RecordingManifest] = [] }
        let ended = Ended()
        recorder.onEnd = { ended.all.append($0) }
        let identity = CaptureIdentity(capturedAt: baseDate, device: testDevice, client: "c", context: nil)
        let file = try await f.store.begin(identity, sampleRate: 16_000, channels: 1)
        try await f.store.markRecording(identity.id)
        var feed = MicrophoneFeed(rate: 16_000, channels: 1)
        for _ in 0..<8 { file.append(feed.next(.speech, count: 2000)) }
        let engine = try OfflineEngine()
        try engine.engine.start()
        recorder.run(identity, engine: engine.engine, file: file, input: nil, silence: nil)
        return (recorder, engine, { ended.all })
    }

    /// Asking Siri to stop interrupts the recording first, because Siri takes
    /// the microphone to listen: on a phone with 0.2.13 that ended a recording
    /// as interrupted before the stop could arrive. A recording that waits
    /// for Stop is saved as stopped when Stop comes, and what follows the
    /// interruption (the route changing under Siri) ends nothing meanwhile.
    @MainActor @Test func stopThatFollowsAnInterruptionSavesTheRecordingAsStopped() async throws {
        let f = RecordingFixture(); defer { f.cleanup() }
        let (recorder, engine, ended) = try await recording(f, grace: .seconds(600))
        await recorder.interrupted("A call or another app took the microphone, so recording stopped.", detail: "AVAudioSessionInterruptionNotification")
        #expect(recorder.isRecording && ended().isEmpty)
        engine.engine.stop()
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine.engine)
        // Longer than the watchdog's second, which must not end it for a stopped engine either.
        try await Task.sleep(for: .milliseconds(1300))
        #expect(recorder.isRecording && ended().isEmpty)

        let saved = try #require(await recorder.stop())
        #expect(saved.state == .saved && saved.interruption == nil && saved.duration == 1)
        #expect(ended() == [saved] && !recorder.isRecording)
        let detail = try #require(recorder.endDetail)
        #expect(detail.hasPrefix("AVAudioSessionInterruptionNotification; Stop came ") && detail.hasSuffix("s later, so it was saved as stopped"))
    }

    /// With no Stop, the wait ends the recording as interrupted, once, as an
    /// interruption always has; and with no wait set (the Watch) it ends at once.
    @MainActor @Test func anInterruptionWithNoStopEndsTheRecordingInterrupted() async throws {
        let f = RecordingFixture(); defer { f.cleanup() }
        let reason = "A call or another app took the microphone, so recording stopped."
        let (recorder, _, ended) = try await recording(f, grace: .milliseconds(150))
        await recorder.interrupted(reason, detail: "AVAudioSessionInterruptionNotification")
        await recorder.interrupted(reason, detail: "again")
        #expect(recorder.isRecording)
        for _ in 0..<300 where ended().isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let saved = try #require(ended().first)
        #expect(ended().count == 1 && !recorder.isRecording)
        #expect(saved.state == .interrupted && saved.interruption == reason && saved.duration == 1)
        #expect(recorder.endDetail?.hasPrefix("AVAudioSessionInterruptionNotification; no Stop came in the ") == true)
        #expect(await recorder.stop() == nil)

        let g = RecordingFixture(); defer { g.cleanup() }
        let (watch, _, watchEnded) = try await recording(g, grace: .zero)
        await watch.interrupted(reason, detail: "AVAudioSessionInterruptionNotification")
        #expect(!watch.isRecording && watchEnded().first?.state == .interrupted)
        #expect(watch.endDetail == "AVAudioSessionInterruptionNotification")

        // A new start does not wait for a Stop that is not coming: the held recording ends first.
        let h = RecordingFixture(); defer { h.cleanup() }
        let (held, _, heldEnded) = try await recording(h, grace: .seconds(600))
        await held.endWait()
        #expect(held.isRecording && !held.isWaitingForStop)
        await held.interrupted(reason, detail: "AVAudioSessionInterruptionNotification")
        #expect(held.isWaitingForStop)
        await held.endWait()
        #expect(!held.isRecording && !held.isWaitingForStop && heldEnded().first?.interruption == reason)
    }

    /// A minute with no speech ends the recording as a normal Stop.
    @MainActor @Test func aMinuteOfSilenceStopsAndSaves() async throws {
        let f = RecordingFixture(); defer { f.cleanup() }
        let recorder = VoiceRecorder(store: f.store)
        var ended: [RecordingManifest] = []
        recorder.onEnd = { ended.append($0) }
        let identity = CaptureIdentity(capturedAt: baseDate, device: testDevice, client: "c", context: nil)
        let file = try await f.store.begin(identity, sampleRate: 16_000, channels: 1)
        try await f.store.markRecording(identity.id)
        let silence = SilenceWatch()
        var feed = MicrophoneFeed(rate: 16_000, channels: 1)
        while !silence.isElapsed {
            let buffer = feed.next(.silence)
            file.append(buffer)
            silence.observe(buffer)
        }
        let engine = try OfflineEngine()
        try engine.engine.start()
        recorder.run(identity, engine: engine.engine, file: file, input: nil, silence: silence)
        for _ in 0..<500 where ended.isEmpty { try await Task.sleep(for: .milliseconds(10)) }

        #expect(!recorder.isRecording && recorder.stoppedForSilence)
        let saved = try #require(ended.first)
        #expect(saved.state == .saved && saved.interruption == nil && (saved.duration ?? 0) >= 60)
    }
}
