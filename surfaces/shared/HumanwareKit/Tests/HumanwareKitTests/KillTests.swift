import Foundation
import SyntheticAudio
import Testing
@testable import HumanwareKit

/// Starts RecordingKillHelper, which records synthetic audio through the same
/// store and writer the app uses, kills it with SIGKILL, and recovers in this
/// process. Runs on macOS with no microphone.
final class HelperRun: @unchecked Sendable {
    let pid: pid_t
    let directory: URL
    private let lock = NSLock()
    private var buffer = Data()
    private var lines: [String] = []

    init(_ mode: String, seconds: Double) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("HumanwareKitKill-\(UUID().uuidString)/recordings", isDirectory: true)
        // posix_spawn with every descriptor closed but stdout and stderr: a child
        // must not inherit another test's queue lock.
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { throw POSIXError(.EMFILE) }
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawn_file_actions_adddup2(&actions, fds[1], 1)
        posix_spawn_file_actions_addinherit_np(&actions, 2)
        defer {
            posix_spawnattr_destroy(&attributes)
            posix_spawn_file_actions_destroy(&actions)
            close(fds[1])
        }
        let arguments = [try Self.helper().path, mode, directory.path, String(seconds)]
        var argv = arguments.map { strdup($0) } + [nil]
        var envp = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var child: pid_t = 0
        let status = posix_spawn(&child, arguments[0], &actions, &attributes, &argv, &envp)
        guard status == 0 else { close(fds[0]); throw POSIXError(POSIXErrorCode(rawValue: status) ?? .EIO) }
        pid = child
        // A plain blocking reader that owns the descriptor and closes it once,
        // at end of file (the child's exit).
        let reader = fds[0]
        Thread.detachNewThread { [self] in
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = read(reader, &chunk, chunk.count)
                if count <= 0 { break }
                lock.withLock {
                    buffer.append(contentsOf: chunk[0..<count])
                    while let newline = buffer.firstIndex(of: 0x0A) {
                        lines.append(String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self))
                        buffer = Data(buffer[(newline + 1)...])
                    }
                }
            }
            close(reader)
        }
    }

    private var exited = false
    private var isRunning: Bool { lock.withLock { !exited } && Foundation.kill(pid, 0) == 0 }

    func cleanup() {
        if !lock.withLock({ exited }) { kill() }
        try? FileManager.default.removeItem(at: directory.deletingLastPathComponent())
    }

    /// The value after the last line starting with `prefix`.
    func last(_ prefix: String) -> String? {
        lock.withLock { lines.last { $0.hasPrefix(prefix + " ") || $0 == prefix } }
            .map { String($0.dropFirst(prefix.count).drop { $0 == " " }) }
    }

    func waitFor(_ prefix: String, timeout: TimeInterval = 20) async throws -> String {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let value = last(prefix) { return value }
            guard isRunning else { break }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        throw CocoaError(.executableLoad, userInfo: [NSLocalizedDescriptionKey: "helper never said \(prefix)"])
    }

    /// SIGKILL: no handler, no flush, no cleanup. Returns the uptime of the kill.
    @discardableResult
    func kill() -> UInt64 {
        let at = DispatchTime.now().uptimeNanoseconds
        Foundation.kill(pid, SIGKILL)
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        lock.withLock { exited = true }
        return at
    }

    var acknowledgedFrames: Int64 { last("frames").flatMap { Int64($0) } ?? 0 }

    /// The helper is built beside the test bundle.
    static func helper() throws -> URL {
        var candidates = Bundle.allBundles.map { $0.bundleURL.deletingLastPathComponent() }
        candidates.append(URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent())
        var package = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { package.deleteLastPathComponent() }
        candidates.append(package.appendingPathComponent(".build/debug"))
        for directory in candidates {
            let url = directory.appendingPathComponent("RecordingKillHelper")
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "RecordingKillHelper not built"])
    }

    var recordingKey: String? {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path))?
            .first { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }
    }
}

extension CaptureQueueTests {
@Suite struct KillTests {
    static let runs = 20

    /// Kills 20 recordings at random moments between 1.5 and 4.5 seconds in.
    /// Loss is the audio "spoken" before the kill (by the wall clock) that is
    /// not on disk afterwards; it includes the 100 ms the microphone buffers.
    @Test(.timeLimit(.minutes(2))) func killWhileRecordingLosesAtMostTwoSeconds() async throws {
        let helpers = try (0..<Self.runs).map { _ in try HelperRun("record", seconds: 60) }
        defer { helpers.forEach { $0.cleanup() } }
        var losses: [Double] = []
        try await withThrowingTaskGroup(of: (Int, UInt64, UInt64, Int64).self) { group in
            for (index, run) in helpers.enumerated() {
                group.addTask {
                    let started = UInt64(try await run.waitFor("started")) ?? 0
                    try await Task.sleep(nanoseconds: UInt64(Double.random(in: 1.5...4.5) * 1e9))
                    let killed = run.kill()
                    return (index, started, killed, run.acknowledgedFrames)
                }
            }
            for try await (index, started, killed, acknowledged) in group {
                let run = helpers[index]
                let key = try #require(run.recordingKey)
                let audio = run.directory.appendingPathComponent(key + ".caf")
                let recovered = try RecordingFile.recover(audio).frames
                // Everything the writer acknowledged is there, and it is exactly the tone: no gap, no repeat.
                #expect(recovered >= acknowledged)
                #expect(try SyntheticTone.firstMismatch(in: audio, frames: recovered) == nil)
                let spoken = Double(killed - started) / 1e9
                let loss = spoken - Double(recovered) / SyntheticTone.sampleRate
                #expect(loss < 2)
                losses.append(loss)

                // Recovery surfaces it as interrupted at its real duration, and it can be sent.
                let dir = TempDir(); defer { dir.cleanup() }
                let queue = makeQueue(dir)
                let store = RecordingStore(directory: run.directory)
                #expect(await store.reconcile(into: queue, device: testDevice, client: "c").isEmpty)
                let item = try #require(try await queue.pending().first)
                #expect(item.recording == RecordingSummary(duration: Double(recovered) / SyntheticTone.sampleRate,
                                                           interruption: "The app stopped while recording."))
                #expect(item.device == CaptureDevice(name: "Kill Test", model: "Mac"))
                let media = try audioFormat(try #require(queue.payloadURL(item)))
                #expect(media.channels == 2 && abs(media.seconds - Double(recovered) / SyntheticTone.sampleRate) < 0.01)
                #expect(await deliverAll(queue, FakeUploads()).delivered == 1)
            }
        }
        let sorted = losses.sorted()
        #expect(sorted.count == Self.runs)
        print(String(format: "SIGKILL loss over %d runs: min %.3f s, median %.3f s, max %.3f s",
                     sorted.count, sorted.first ?? -1, sorted[sorted.count / 2], sorted.last ?? -1))
    }

    @Test(.timeLimit(.minutes(1))) func killImmediatelyAfterStopLosesNothing() async throws {
        let run = try HelperRun("stop", seconds: 2.5)
        defer { run.cleanup() }
        let saved = try #require(Int64(try await run.waitFor("saved")))
        run.kill()
        let key = try #require(run.recordingKey)
        #expect(saved == 110_250)
        #expect(try RecordingFile.recover(run.directory.appendingPathComponent(key + ".caf")).frames == saved)
        #expect(try SyntheticTone.firstMismatch(in: run.directory.appendingPathComponent(key + ".caf"), frames: saved) == nil)

        let dir = TempDir(); defer { dir.cleanup() }
        let queue = makeQueue(dir)
        let store = RecordingStore(directory: run.directory)
        #expect(await store.list().map(\.state) == [.saved])
        _ = await store.reconcile(into: queue, device: testDevice, client: "c")
        #expect(try await queue.pending().first?.recording == RecordingSummary(duration: 2.5, interruption: nil))
    }

    /// Stop, then the app is suspended or killed before a long note's M4A is
    /// made: the next launch, or the next background wake that relaunches the
    /// app, encodes it again from the saved audio and hands it over once.
    @Test(.timeLimit(.minutes(2))) func killWhileEncodingALongNoteResumesAtNextLaunch() async throws {
        let run = try HelperRun("encoding", seconds: 900)
        defer { run.cleanup() }
        let saved = try #require(Int64(try await run.waitFor("saved", timeout: 60)))
        _ = try await run.waitFor("encoding")
        try await Task.sleep(nanoseconds: 300_000_000)
        run.kill()
        let key = try #require(run.recordingKey)
        try #require(run.last("encoded") == nil, "the encode finished before the kill; the test did not exercise it")
        let names = try FileManager.default.contentsOfDirectory(atPath: run.directory.path)
        #expect(!names.contains(key + ".m4a"))
        #expect(names.contains { $0.hasPrefix(".tmp-") }, "a partial encode was left behind")

        let dir = TempDir(); defer { dir.cleanup() }
        let queue = makeQueue(dir)
        let store = RecordingStore(directory: run.directory)
        #expect(await store.reconcile(into: queue, device: testDevice, client: "c").isEmpty)
        #expect((try? FileManager.default.contentsOfDirectory(atPath: run.directory.path)) == [])
        let item = try #require(try await queue.pending().first)
        #expect(try await queue.pending().count == 1)
        #expect(item.recording == RecordingSummary(duration: Double(saved) / SyntheticTone.sampleRate, interruption: nil))
        let media = try audioFormat(try #require(queue.payloadURL(item)))
        #expect(media.channels == 2 && abs(media.seconds - 900) < 0.05)
        // A second pass, as the next wake would run, finds nothing more to do.
        #expect(await store.reconcile(into: queue, device: testDevice, client: "c").isEmpty)
        #expect(await deliverAll(queue, FakeUploads()).delivered == 1)
        #expect(try await queue.delivered().count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func killBetweenStopAndAdoptionSendsTheMediaAlreadyMade() async throws {
        let run = try HelperRun("encode", seconds: 2)
        defer { run.cleanup() }
        _ = try await run.waitFor("encoded")
        run.kill()
        let key = try #require(run.recordingKey)
        let encoded = try Data(contentsOf: run.directory.appendingPathComponent(key + ".m4a"))

        let dir = TempDir(); defer { dir.cleanup() }
        let uploads = FakeUploads()
        let queue = makeQueue(dir)
        #expect(await RecordingStore(directory: run.directory).reconcile(into: queue, device: testDevice, client: "c").isEmpty)
        #expect((try? FileManager.default.contentsOfDirectory(atPath: run.directory.path)) == [])
        #expect(await deliverAll(queue, uploads).delivered == 1)
        #expect(uploads.forms().first?.file("audio")?.data == encoded)
    }
}
}
