#if os(iOS)
import AVFAudio
import HumanwareShared
import Observation
@preconcurrency import Speech

/// Speech to the text of a note, recognized on this device only. The
/// recognizer is required to run locally, so the audio is neither kept nor
/// sent anywhere; where the device cannot do that for its language there is
/// no dictation here, and the keyboard's own still works. The words arrive as
/// they are recognized and stay editable.
@MainActor @Observable
final class Dictation {
    private(set) var isListening = false
    /// Why dictation did not start, for the owner.
    private(set) var problem: String?
    /// Receives everything said since `start`, each time it grows or is corrected.
    @ObservationIgnored var onText: ((String) -> Void)?
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var task: SFSpeechRecognitionTask?
    @ObservationIgnored private var said = DictatedText()
    /// Counts starts, so a late result from an earlier one is ignored.
    @ObservationIgnored private var run = 0
    /// False once `stop` is called, so a start still asking for permission does not open the microphone afterwards.
    @ObservationIgnored private var wanted = false

    /// Whether this device recognizes its language without sending audio anywhere.
    static var isSupported: Bool { SFSpeechRecognizer()?.supportsOnDeviceRecognition == true }

    func start() async {
        guard !isListening else { return }
        problem = nil
        wanted = true
        guard await Self.permitted() else {
            problem = "Allow Speech Recognition and the microphone in Settings to dictate."
            return
        }
        guard wanted, !isListening else { return }
        guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else {
            problem = "Dictation is not available on this device right now."
            return
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        let engine = AVAudioEngine()
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { throw CocoaError(.featureUnsupported) }
            Self.installTap(on: input, format: format, into: request)
            engine.prepare()
            try engine.start()
        } catch {
            engine.inputNode.removeTap(onBus: 0)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            problem = "Dictation could not start."
            return
        }
        run += 1
        let run = run
        said = DictatedText()
        self.engine = engine
        self.request = request
        task = Self.recognize(with: recognizer, request) { [weak self] transcript, ended in
            Task { @MainActor in self?.heard(transcript, ended: ended, run: run) }
        }
        isListening = true
    }

    /// Stops the microphone. The recognizer finishes what it heard, so the
    /// last words may still arrive just after. `releasingAudio` is false when
    /// a voice recording has just taken the microphone: the audio session is
    /// then the recorder's, and is left as it is.
    func stop(releasingAudio: Bool = true) {
        wanted = false
        guard isListening else { return }
        isListening = false
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        request?.endAudio()
        task?.finish()
        engine = nil
        request = nil
        task = nil
        if releasingAudio { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
    }

    private func heard(_ transcript: String?, ended: Bool, run: Int) {
        guard run == self.run else { return }
        if let transcript {
            said.hear(transcript)
            onText?(said.text)
        }
        // The recognizer ended by itself: an error, or the audio system took the microphone.
        if ended { stop() }
    }

    // The system calls these blocks on its own threads. Written inside a
    // main-actor method they would be bound to the main actor and Swift would
    // stop the process at the first call, so they are made here, outside any actor.

    private nonisolated static func installTap(on node: AVAudioNode, format: AVAudioFormat,
                                               into request: SFSpeechAudioBufferRecognitionRequest) {
        node.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in request.append(buffer) }
    }

    private nonisolated static func recognize(with recognizer: SFSpeechRecognizer, _ request: SFSpeechAudioBufferRecognitionRequest,
                                              report: @escaping @Sendable (String?, Bool) -> Void) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            report(result?.bestTranscription.formattedString, error != nil || result?.isFinal == true)
        }
    }

    private nonisolated static func permitted() async -> Bool {
        let speech = await withCheckedContinuation { done in
            SFSpeechRecognizer.requestAuthorization { done.resume(returning: $0 == .authorized) }
        }
        guard speech else { return false }
        return await AVAudioApplication.requestRecordPermission()
    }
}
#endif
