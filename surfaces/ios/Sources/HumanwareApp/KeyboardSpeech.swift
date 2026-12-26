#if os(iOS)
import AVFAudio
import FluidAudio
import HumanwareShared
import SwiftUI
import UIKit

/// Short, explicit sessions only. Audio never enters the capture queue or keyboard container.
@MainActor
final class KeyboardSpeech {
    private let activity = RecordingActivity()
    private var recorder: AVAudioRecorder?
    private var task: Task<Void, Never>?
    var active: Bool { task != nil }

    static var ready: Bool {
        AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory())
            && AVAudioApplication.shared.recordPermission == .granted
    }

    func start() throws {
        guard !active, let bridge = KeyboardBridge.current, let request = try bridge.available(),
              request.action == .dictate
        else { throw CaptureIntentError("Tap the keyboard mic first.") }
        guard Self.ready else {
            try bridge.report(.failed("Set up dictation in app Settings"), for: request.id)
            throw CaptureIntentError("Set up keyboard dictation in app Settings first.")
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("keyboard-audio.caf")
        let session = AVAudioSession.sharedInstance()
        do {
            try activity.start(startedAt: Date())
            activity.onLost = { [weak self] _ in self?.cancel() }
            try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let input = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000,
                AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16
            ])
            recorder = input
            guard input.prepareToRecord() else { throw CaptureIntentError("Cannot prepare microphone.") }
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
            guard input.record(forDuration: 60) else { throw CaptureIntentError("Cannot start microphone.") }
            try bridge.report(.listening, for: request.id)
        } catch {
            releaseMic()
            removeAudio(url)
            try bridge.report(.failed("Could not start dictation"), for: request.id)
            throw error
        }
        task = Task { await self.run(bridge, request.id, url) }
    }

    func cancel() { task?.cancel() }

    private func releaseMic() {
        recorder?.stop()
        recorder = nil
        activity.end()
        do { try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        catch { NSLog("Keyboard audio session could not deactivate") }
    }

    private func removeAudio(_ url: URL) {
        do { try FileManager.default.removeItem(at: url) }
        catch CocoaError.fileNoSuchFile { return }
        catch { NSLog("Keyboard temporary audio cleanup failed") }
    }

    private func run(_ bridge: KeyboardBridge, _ id: UUID, _ url: URL) async {
        var background = UIBackgroundTaskIdentifier.invalid
        defer {
            if recorder != nil { releaseMic() }
            removeAudio(url)
            task = nil
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
        }
        do {
            while try bridge.cancelled(id) == nil {
                try await Task.sleep(for: .milliseconds(120))
                guard try bridge.request()?.id == id, recorder?.isRecording == true else {
                    throw CancellationError()
                }
            }
            guard try bridge.cancelled(id) == false else { throw CancellationError() }
            background = UIApplication.shared.beginBackgroundTask { [weak self] in self?.cancel() }
            releaseMic()
            try bridge.report(.processing, for: id)
            let text = try await Self.transcribe(url)
            try Task.checkCancellation()
            guard try bridge.request()?.id == id, try bridge.cancelled(id) == false else {
                throw CancellationError()
            }
            try bridge.report(text.isEmpty ? .failed("No speech heard") : .text(text), for: id)
        } catch {
            do { try bridge.report(.failed("Dictation stopped · try again"), for: id) }
            catch { NSLog("Keyboard unavailable") }
        }
    }

    private nonisolated static func transcribe(_ url: URL) async throws -> String {
        let models = try AsrModels.loadLocal(from: AsrModels.defaultCacheDirectory())
        let engine = AsrManager(models: models)
        var state = try TdtDecoderState()
        let result = try await engine.transcribe(url, decoderState: &state)
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct KeyboardSettings: View {
    @State private var working = false
    @State private var status = KeyboardSpeech.ready ? "Ready" : "Not set up"

    var body: some View {
        Section {
            LabeledContent("Parakeet v3", value: status)
            Button("Set up offline dictation") {
                working = true
                Task {
                    defer { working = false }
                    guard await AVAudioApplication.requestRecordPermission() else {
                        status = "Allow microphone in Settings"; return
                    }
                    status = "Downloading model…"
                    do {
                        _ = try await AsrModels.downloadAndLoad()
                        status = KeyboardSpeech.ready ? "Ready" : "Model unavailable"
                    } catch { status = "Download failed · retry" }
                }
            }.disabled(working || KeyboardSpeech.ready)
        } header: { Text("Keyboard") } footer: {
            Text("First setup downloads a speech model. Add the keyboard in Settings → General → Keyboard → Keyboards, then allow Full Access for app handoffs. Typing stays local. Add Dictate to Control Center. Tap the keyboard mic, use Dictate, then tap Stop on the keyboard to insert. Live Activity Stop cancels. Limit: 60 seconds.")
        }
    }
}
#endif
