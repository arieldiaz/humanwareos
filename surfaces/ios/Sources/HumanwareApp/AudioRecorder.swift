import AVFoundation
import Foundation
import Observation

/// Records one voice note to a temporary AAC file and hands back its bytes.
/// The file is removed as soon as the bytes are read; the capture queue owns
/// the durable copy.
@MainActor @Observable
public final class AudioRecorder {
    public enum Failure: Error { case microphoneDenied, couldNotStart }

    public private(set) var isRecording = false
    public private(set) var startedAt: Date?
    private var recorder: AVAudioRecorder?
    private var file: URL?

    public init() {}

    public func start() async throws {
        guard !isRecording else { return }
        guard await AVCaptureDevice.requestAccess(for: .audio) else { throw Failure.microphoneDenied }
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .spokenAudio)
        try session.setActive(true)
        #endif
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("capture-\(UUID().uuidString).m4a")
        let recorder = try AVAudioRecorder(url: file, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ])
        guard recorder.record() else { throw Failure.couldNotStart }
        self.recorder = recorder
        self.file = file
        startedAt = Date()
        isRecording = true
    }

    /// Stops and returns the recording, or nil when nothing usable was recorded.
    public func stop() -> (data: Data, fileName: String)? {
        defer { cleanUp() }
        guard let recorder, let file else { return nil }
        recorder.stop()
        guard let data = try? Data(contentsOf: file), !data.isEmpty else { return nil }
        return (data, "Capture.m4a")
    }

    public func cancel() {
        recorder?.stop()
        cleanUp()
    }

    private func cleanUp() {
        if let file { try? FileManager.default.removeItem(at: file) }
        recorder = nil
        file = nil
        startedAt = nil
        isRecording = false
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}
