import AVFAudio
import Foundation
import SyntheticAudio
import Testing
@testable import HumanwareKit

/// A recording store and a queue side by side, as in the App Group container.
struct RecordingFixture {
    let dir = TempDir()
    let store: RecordingStore
    let queue: CaptureQueue
    let uploads = FakeUploads()

    init(freeSpace: RecordingStore.FreeSpace? = { 10_000_000_000 }) {
        store = RecordingStore(directory: dir.url.deletingLastPathComponent().appendingPathComponent("recordings"),
                               freeSpace: freeSpace)
        queue = makeQueue(dir)
    }

    func cleanup() { dir.cleanup() }

    func recordingFiles() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: store.directory.path)) ?? []).sorted()
    }

    func reconcile() async -> [RecordingManifest] {
        await store.reconcile(into: queue, device: testDevice, client: "ios/1.0 (12)")
    }

    /// Begins a recording and writes `seconds` of the tone; stops unless told not to.
    func record(_ seconds: Double, tone: SyntheticTone, stop: Bool = true, at offset: TimeInterval = 0)
        async throws -> (CaptureIdentity, RecordingFile) {
        let identity = CaptureIdentity(capturedAt: baseDate.addingTimeInterval(offset), device: testDevice,
                                       client: "ios/1.0 (12)", context: "works")
        let file = try await store.begin(identity, sampleRate: SyntheticTone.sampleRate, channels: 2)
        try await store.markRecording(identity.id)
        let total = Int64(seconds * SyntheticTone.sampleRate)
        var written: Int64 = 0
        while written < total {
            let count = min(Int64(SyntheticTone.framesPerSecond), total - written)
            file.append(count == Int64(SyntheticTone.framesPerSecond) && written % Int64(SyntheticTone.framesPerSecond) == 0
                        ? tone.second(written / Int64(SyntheticTone.framesPerSecond))
                        : tone.frames(from: written, count: Int(count)))
            written += count
        }
        if stop { try await store.finish(identity.id, file: file) }
        return (identity, file)
    }
}

func audioFormat(_ url: URL) throws -> (channels: Int, rate: Double, seconds: Double) {
    let file = try AVAudioFile(forReading: url)
    return (Int(file.fileFormat.channelCount), file.fileFormat.sampleRate, Double(file.length) / file.fileFormat.sampleRate)
}

/// An audio engine that renders silence on request instead of using hardware,
/// so a tap can be exercised where there is no microphone.
final class OfflineEngine: @unchecked Sendable {
    let engine = AVAudioEngine()
    let source: AVAudioSourceNode

    nonisolated init() throws {
        let format = SyntheticTone.format
        source = AVAudioSourceNode(format: format) { _, _, _, buffers in
            for buffer in UnsafeMutableAudioBufferListPointer(buffers) { memset(buffer.mData, 0, Int(buffer.mDataByteSize)) }
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
    }

    /// Renders on a thread of its own, as the audio system does.
    nonisolated func render(seconds: Double) async throws {
        try engine.start()
        let result: Result<Void, any Error> = await withCheckedContinuation { done in
            Thread.detachNewThread { [self] in
                done.resume(returning: Result {
                    let out = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096)!
                    for _ in 0..<Int(seconds * SyntheticTone.sampleRate / 4096) { _ = try engine.renderOffline(4096, to: out) }
                })
            }
        }
        engine.stop()
        try result.get()
    }
}

@Suite struct RecordingStoreTests {
    let tone = SyntheticTone()

    @Test func manifestIsCommittedBeforeTheMicrophoneStarts() async throws {
        let f = RecordingFixture(); defer { f.cleanup() }
        let identity = CaptureIdentity(capturedAt: baseDate, device: testDevice, client: "c", context: nil)
        let file = try await f.store.begin(identity, sampleRate: 48_000, channels: 1)
        #expect(await f.store.list().map(\.state) == [.preparing])
        #expect(f.recordingFiles() == [identity.sequenceKey + ".caf", identity.sequenceKey + ".json"])
        #expect(try audioFormat(file.url).channels == 1)
        #expect(try audioFormat(file.url).seconds == 0)
        #expect(try f.store.directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }

    /// The audio system calls the recorder's tap on its own thread, never the
    /// main one. A tap tied to the main actor stops the process at the first
    /// buffer, which no test that feeds the file directly can see; here an
    /// engine with no hardware calls the tap the recorder installs.
    @MainActor @Test func tapInstalledByTheRecorderRunsOffTheMainThread() async throws {
        let f = RecordingFixture(); defer { f.cleanup() }
        let identity = CaptureIdentity(capturedAt: baseDate, device: testDevice, client: "c", context: nil)
        let file = try await f.store.begin(identity, sampleRate: SyntheticTone.sampleRate, channels: 2)
        let engine = try OfflineEngine()
        VoiceRecorder.installTap(on: engine.source, format: SyntheticTone.format, into: file)
        try await engine.render(seconds: 1)
        for _ in 0..<200 where file.frames == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(file.frames > 0)
    }

    @Test func stopSavesEverythingAndHandsOverOnce() async throws {
        let f = RecordingFixture(); defer { f.cleanup() }
        let (identity, file) = try await f.record(3.5, tone: tone)
        let saved = try #require(await f.store.list().first)
        #expect(saved.state == .saved && saved.duration == 3.5 && saved.interruption == nil)
        #expect(try SyntheticTone.firstMismatch(in: file.url, frames: 154_350) == nil)

        #expect(await f.reconcile().isEmpty)
        #expect(f.recordingFiles().isEmpty)
        let item = try #require(try await f.queue.pending().first)
        #expect(item.sequenceKey == identity.sequenceKey && item.context == "works")
        #expect(item.recording == RecordingSummary(duration: 3.5, interruption: nil))
        let media = try #require(f.queue.payloadURL(item))
        let format = try audioFormat(media)
        #expect(format.channels == 2 && format.rate == 44_100 && abs(format.seconds - 3.5) < 0.01)
        #expect(abs(try SyntheticTone.measuredFrequency(in: media, at: 1.25, channel: 0) - 275) < 5)
        #expect(abs(try SyntheticTone.measuredFrequency(in: media, at: 2.25, channel: 1) - 495) < 8)

        let bytes = try Data(contentsOf: media)
        #expect(await f.reconcile().isEmpty)
        #expect(try await f.queue.pending().count == 1)
        #expect(await deliverAll(f.queue, f.uploads).delivered == 1)
        #expect(f.uploads.forms().first?.file("audio")?.data == bytes)
    }

    @Test func monoInputIsSentAsStereo() async throws {
        let f = RecordingFixture(); defer { f.cleanup() }
        let identity = CaptureIdentity(capturedAt: baseDate, device: testDevice, client: "c", context: nil)
        let file = try await f.store.begin(identity, sampleRate: 48_000, channels: 1)
        let mono = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!, frameCapacity: 48_000)!
        mono.frameLength = 48_000
        for i in 0..<48_000 { mono.floatChannelData![0][i] = Float(sin(2 * Double.pi * 440 * Double(i) / 48_000) * 0.4) }
        for _ in 0..<2 { file.append(mono) }
        try await f.store.finish(identity.id, file: file)
        _ = await f.reconcile()
        let item = try #require(try await f.queue.pending().first)
        let media = try #require(f.queue.payloadURL(item))
        let format = try audioFormat(media)
        #expect(format.channels == 2 && format.rate == 44_100 && abs(format.seconds - 2) < 0.01)
        #expect(abs(try SyntheticTone.measuredFrequency(in: media, at: 1, channel: 1) - 440) < 5)
    }

    @Test func aRecordingThisProcessIsWritingIsLeftAlone() async throws {
        let f = RecordingFixture(); defer { f.cleanup() }
        let (identity, file) = try await f.record(1, tone: tone, stop: false)
        #expect(await f.reconcile().map(\.state) == [.recording])
        #expect(try await f.queue.pending().isEmpty)
        try await f.store.finish(identity.id, file: file, interruption: "A call or another app took the microphone, so recording stopped.")
        #expect(await f.reconcile().isEmpty)
        #expect(try await f.queue.pending().first?.recording?.interruption?.hasPrefix("A call") == true)
    }

    @Test func nothingRecordedLeavesNothing() async throws {
        let f = RecordingFixture(); defer { f.cleanup() }
        let (identity, file) = try await f.record(0, tone: tone, stop: false)
        #expect(try await f.store.finish(identity.id, file: file) == nil)
        #expect(f.recordingFiles().isEmpty)
    }

    @Test func lowStorageRefusesToStartAndLeavesNothing() async throws {
        let f = RecordingFixture(freeSpace: { RecordingStore.minimumFreeToStart - 1 }); defer { f.cleanup() }
        let identity = CaptureIdentity(capturedAt: baseDate, device: testDevice, client: "c", context: nil)
        await #expect(throws: RecordingStoreError.lowStorage) {
            _ = try await f.store.begin(identity, sampleRate: 44_100, channels: 2)
        }
        #expect(await f.store.list().isEmpty)
    }

    /// Stands in for the files before the first unlock after a restart, which
    /// macOS cannot reproduce: a directory nothing can be written to.
    @Test func anUnwritableStoreRefusesBeforeTheMicrophoneAndLeavesNothing() async throws {
        let f = RecordingFixture(); defer { f.cleanup() }
        try await f.store.checkWritable()
        #expect(f.recordingFiles().isEmpty, "the probe leaves nothing behind")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: f.store.directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: f.store.directory.path) }
        await #expect(throws: RecordingStoreError.storageLocked) { try await f.store.checkWritable() }
        #expect(VoiceRecorder.Failure.storageLocked.errorDescription?.contains("unlock it once") == true)
        #expect(await f.store.list().isEmpty && f.recordingFiles().isEmpty)
    }

    @Test func audioWithoutAManifestIsRecoveredAsInterrupted() async throws {
        let f = RecordingFixture(); defer { f.cleanup() }
        let (lost, _) = try await f.record(1, tone: tone)
        let (corrupt, _) = try await f.record(2, tone: tone, at: 10)
        try FileManager.default.removeItem(at: f.store.directory.appendingPathComponent(lost.sequenceKey + ".json"))
        try Data("{not json".utf8).write(to: f.store.directory.appendingPathComponent(corrupt.sequenceKey + ".json"))

        #expect(await f.reconcile().isEmpty)
        let items = try await f.queue.pending()
        #expect(items.map(\.sequenceKey) == [lost.sequenceKey, corrupt.sequenceKey])
        #expect(items.map(\.capturedAt) == [lost.capturedAt, corrupt.capturedAt])
        #expect(items.map { $0.recording?.duration } == [1, 2])
        #expect(items.allSatisfy { $0.recording?.interruption == "Recovered without its record." })
    }

    @Test func manifestsWithoutAudio() async throws {
        let f = RecordingFixture(); defer { f.cleanup() }
        let never = CaptureIdentity(capturedAt: baseDate, device: testDevice, client: "c", context: nil)
        _ = try await f.store.begin(never, sampleRate: 44_100, channels: 2)
        try FileManager.default.removeItem(at: f.store.audioURL(never.sequenceKey))
        let (gone, _) = try await f.record(1, tone: tone, at: 5)
        try FileManager.default.removeItem(at: f.store.audioURL(gone.sequenceKey))
        let unreadable = "000000000000009-not-a-recording"
        try Data("{".utf8).write(to: f.store.directory.appendingPathComponent(unreadable + ".json"))

        // A crash between begin and the first sample leaves an empty recording, which is removed.
        let (empty, _) = try await f.record(0, tone: tone, stop: false, at: 20)
        let restarted = RecordingStore(directory: f.store.directory)
        let left = await restarted.reconcile(into: f.queue, device: testDevice, client: "c")

        // Started but never had audio: removed. Saved and then lost its audio: kept and shown.
        #expect(left.map(\.id) == [gone.id])
        #expect(left.first?.problem == "The audio for this recording is missing.")
        #expect(f.recordingFiles() == [unreadable + ".json", gone.sequenceKey + ".json"].sorted())
        #expect(!f.recordingFiles().contains { $0.hasPrefix(empty.sequenceKey) })
        #expect(try await f.queue.pending().isEmpty)
    }

    @Test func failedAdoptionLeavesTheRecordingVisibleAndRetries() async throws {
        let f = RecordingFixture(); defer { f.cleanup() }
        try FileManager.default.createDirectory(at: f.dir.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("in the way".utf8).write(to: f.dir.url) // the queue cannot create its directory
        let (identity, _) = try await f.record(1, tone: tone)

        let left = await f.reconcile()
        #expect(left.map(\.id) == [identity.id])
        #expect(left.first?.problem != nil && left.first?.state == .saved)
        #expect(f.recordingFiles() == [identity.sequenceKey + ".caf", identity.sequenceKey + ".json", identity.sequenceKey + ".m4a"])
        let encoded = try Data(contentsOf: f.store.mediaURL(identity.sequenceKey))

        try FileManager.default.removeItem(at: f.dir.url)
        #expect(await f.reconcile().isEmpty)
        let item = try #require(try await f.queue.pending().first)
        #expect(try Data(contentsOf: try #require(f.queue.payloadURL(item))) == encoded) // not encoded again
    }

    @Test func crashBetweenLinkAndRecordIsAdoptedOnce() async throws {
        let f = RecordingFixture(); defer { f.cleanup() }
        let (identity, _) = try await f.record(1, tone: tone)
        let key = identity.sequenceKey
        try UploadEncoder.encode(f.store.audioURL(key), to: f.store.mediaURL(key))
        try FileManager.default.createDirectory(at: f.dir.url, withIntermediateDirectories: true)
        #expect(link(f.store.mediaURL(key).path, f.dir.url.appendingPathComponent(key + ".payload").path) == 0)
        let encoded = try Data(contentsOf: f.store.mediaURL(key))

        #expect(await f.reconcile().isEmpty)
        #expect(f.dir.files() == [key + ".json", key + ".payload"])
        #expect(try Data(contentsOf: f.dir.url.appendingPathComponent(key + ".payload")) == encoded)
    }

    @Test func crashAfterAdoptionBeforeCleanupIsNotSentTwice() async throws {
        let f = RecordingFixture(); defer { f.cleanup() }
        let (identity, _) = try await f.record(1, tone: tone)
        let key = identity.sequenceKey
        try UploadEncoder.encode(f.store.audioURL(key), to: f.store.mediaURL(key))
        try await f.queue.adopt(identity, media: f.store.mediaURL(key), recording: RecordingSummary(duration: 1, interruption: nil),
                                location: nil)

        #expect(await f.reconcile().isEmpty)
        #expect(f.recordingFiles().isEmpty)
        #expect(try await f.queue.pending().count == 1)
    }

    @Test func discardRemovesOnlyWhatTheOwnerChose() async throws {
        let f = RecordingFixture(); defer { f.cleanup() }
        let (kept, _) = try await f.record(1, tone: tone)
        let (dropped, _) = try await f.record(1, tone: tone, at: 1)
        let (active, _) = try await f.record(1, tone: tone, stop: false, at: 2)
        try await f.store.discard(dropped.id)
        await #expect(throws: CaptureError.notFound(active.id)) { try await f.store.discard(active.id) }
        #expect(await f.store.list().map(\.id) == [kept.id, active.id])
    }

    @Test func locationIsAddedWithoutChangingIdentity() async throws {
        let f = RecordingFixture(); defer { f.cleanup() }
        let (identity, _) = try await f.record(1, tone: tone)
        await f.store.setLocation(CaptureLocation(latitude: 40.7, longitude: -74, city: "Example City"), for: identity.id)
        _ = await f.reconcile()
        let item = try #require(try await f.queue.pending().first)
        #expect(item.location?.city == "Example City" && item.capturedAt == identity.capturedAt && item.id == identity.id)
    }

    /// An hour of synthetic stereo audio, written faster than real time, ends as
    /// one valid stereo AAC file of about 52 MB.
    @Test(.timeLimit(.minutes(5))) func sixtyMinuteRecording() async throws {
        let f = RecordingFixture(); defer { f.cleanup() }
        let (identity, file) = try await f.record(3600, tone: tone)
        #expect(file.frames == 3600 * 44_100)
        #expect(await f.store.list().first?.duration == 3600)
        #expect(await f.reconcile().isEmpty)

        let item = try #require(try await f.queue.pending().first)
        #expect(item.sequenceKey == identity.sequenceKey && item.recording?.duration == 3600)
        let media = try #require(f.queue.payloadURL(item))
        let size = try #require(try FileManager.default.attributesOfItem(atPath: media.path)[.size] as? Int)
        let format = try audioFormat(media)
        print("60-minute recording: \(size) bytes, \(format.channels) channels, \(format.rate) Hz, \(format.seconds) s")
        #expect((49_000_000...55_000_000).contains(size))
        #expect(format.channels == 2 && format.rate == 44_100 && abs(format.seconds - 3600) < 0.05)
        for second in [0, 1830, 3599] as [Int64] {
            let expected = SyntheticTone.frequency(second: second)
            #expect(abs(try SyntheticTone.measuredFrequency(in: media, at: Double(second) + 0.25, channel: 0) - expected) < 6)
        }
    }
}

@Suite struct AbandonedStartTests {
    /// A start tried again begins a recording for each try. One that failed
    /// before it ran leaves nothing: no manifest, no audio, nothing for the
    /// queue, and the same recording can begin again at the next try. `finish`
    /// would keep audio that had been written; `abandon` does not.
    @Test func anAbandonedTryLeavesNoRecordingBehind() async throws {
        let f = RecordingFixture(); defer { f.cleanup() }
        let identity = CaptureIdentity(capturedAt: baseDate, device: testDevice, client: "c", context: nil)
        for _ in 0..<2 {
            let file = try await f.store.begin(identity, sampleRate: 16_000, channels: 1)
            var feed = MicrophoneFeed(rate: 16_000, channels: 1)
            file.append(feed.next(.speech, count: 2000))
            try await f.store.abandon(identity.id, file: file)
            #expect(f.recordingFiles().isEmpty)
            #expect(await f.store.list().isEmpty)
            #expect(await f.reconcile().isEmpty)
            #expect(try await f.queue.pending().isEmpty)
        }
        // The next try's recording is an ordinary one.
        let file = try await f.store.begin(identity, sampleRate: 16_000, channels: 1)
        try await f.store.markRecording(identity.id)
        var feed = MicrophoneFeed(rate: 16_000, channels: 1)
        for _ in 0..<8 { file.append(feed.next(.speech, count: 2000)) }
        let saved = try #require(try await f.store.finish(identity.id, file: file))
        #expect(saved.state == .saved && saved.duration == 1)
        #expect(await f.store.list().count == 1)
    }
}
