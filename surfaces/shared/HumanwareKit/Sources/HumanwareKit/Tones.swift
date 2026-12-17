import AVFAudio
import Foundation

/// Plays a `CueTone`, only into headphones or a Bluetooth headset, never a
/// device's speaker; the iPhone and the Watch use it alike. While recording it
/// plays through the recording's own session, which can play only when a
/// headset is the microphone; otherwise it opens a short playback session that
/// mixes with other audio and closes it afterwards, unless a recording has
/// taken the session meanwhile. Where the system routes that short session to
/// the device's speaker, nothing plays. Nothing here is proven on a device.
@MainActor
public final class Tones {
    private var player: AVAudioPlayer?
    private var release: Task<Void, Never>?

    public init() {}

    /// `recording` is whether the recorder holds the session now;
    /// `canRelease` is asked before the playback session is closed.
    public func play(_ tone: CueTone, recording: Bool, canRelease: @escaping @MainActor () -> Bool) {
        #if os(iOS) || os(watchOS)
        let session = AVAudioSession.sharedInstance()
        if !recording {
            guard (try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])) != nil else { return }
        }
        guard Self.isPrivate(session.currentRoute) else { return }
        if !recording {
            guard (try? session.setActive(true)) != nil else { return }
        }
        guard let player = try? AVAudioPlayer(data: tone.wav, fileTypeHint: "com.microsoft.waveform-audio") else { return }
        player.play()
        self.player = player
        release?.cancel()
        release = nil
        guard !recording else { return }
        release = Task { [weak self] in
            try? await Task.sleep(for: .seconds(tone.duration + 0.2))
            guard !Task.isCancelled, canRelease() else { return }
            self?.player = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
    }

    /// Plays `started` once the recording `id` has its first audio on disk,
    /// the moment the app's button turns red; not at all if that recording
    /// ends first or no audio arrives within two seconds.
    public func playStarted(_ recorder: VoiceRecorder, id: UUID, canRelease: @escaping @MainActor () -> Bool) {
        Task { [weak self] in
            for _ in 0..<100 {
                guard recorder.current?.id == id else { return }
                if recorder.savedDuration > 0 {
                    self?.play(.started, recording: true, canRelease: canRelease)
                    return
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    #if os(iOS) || os(watchOS)
    /// Headphones or Bluetooth: something only the owner hears.
    static func isPrivate(_ route: AVAudioSessionRouteDescription) -> Bool {
        let ports: Set<AVAudioSession.Port> = [.headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE]
        return !route.outputs.isEmpty && route.outputs.allSatisfy { ports.contains($0.portType) }
    }
    #endif
}
