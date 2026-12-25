import AVFAudio
import Foundation

/// Plays a `CueTone`, only into headphones or a Bluetooth headset, never a
/// device's speaker; the iPhone and the Watch use it alike. While recording it
/// plays through the recording's own session, which can play only when a
/// headset is the microphone; otherwise it opens a short playback session that
/// mixes with other audio and closes it afterwards, unless a recording has
/// taken the session meanwhile. Where the system routes that short session to
/// the device's speaker, nothing plays. `play` says why when nothing played,
/// so its caller can try again once the audio system lets go. Nothing here
/// is proven on a device.
@MainActor
public final class Tones {
    private var player: AVAudioPlayer?
    private var release: Task<Void, Never>?

    public init() {}

    /// Why a tone did not play.
    public enum Silence: Error, Equatable, Sendable {
        /// The route is a speaker, or there is none: never played, by design.
        case notPrivate
        /// The audio system refused; worth trying again shortly.
        case refused(String)

        public var text: String {
            switch self {
            case .notPrivate: "no headphones or headset to play it in"
            case .refused(let why): why
            }
        }
    }

    /// `recording` is whether the recorder holds the session now;
    /// `canRelease` is asked before the playback session is closed. Returns
    /// nil when the tone started playing, or why it did not.
    @discardableResult
    public func play(_ tone: CueTone, recording: Bool, canRelease: @escaping @MainActor () -> Bool) -> Silence? {
        #if os(iOS) || os(watchOS)
        func refused(_ step: String, _ error: any Error) -> Silence {
            .refused("\(step): \((error as NSError).domain) \((error as NSError).code)")
        }
        let session = AVAudioSession.sharedInstance()
        if !recording {
            do { try session.setCategory(.playback, mode: .default, options: [.mixWithOthers]) } catch { return refused("playback category", error) }
        }
        guard Self.isPrivate(session.currentRoute) else { return .notPrivate }
        if !recording {
            do { try session.setActive(true) } catch { return refused("playback session", error) }
        }
        let player: AVAudioPlayer
        do { player = try AVAudioPlayer(data: tone.wav, fileTypeHint: "com.microsoft.waveform-audio") } catch { return refused("player", error) }
        guard player.play() else { return .refused("the player did not start") }
        self.player = player
        release?.cancel()
        release = nil
        guard !recording else { return nil }
        release = Task { [weak self] in
            try? await Task.sleep(for: .seconds(tone.duration + 0.2))
            guard !Task.isCancelled, canRelease() else { return }
            self?.player = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        return nil
        #else
        return .notPrivate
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
