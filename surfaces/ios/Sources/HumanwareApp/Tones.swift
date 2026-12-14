import AVFoundation
import Foundation
import HumanwareShared

/// Plays a `CueTone`, only into headphones or a Bluetooth headset, never the
/// phone's speaker. While recording it plays through the recording's own
/// session, which can play only when a headset is the microphone; otherwise
/// it opens a short playback session that mixes with other audio and closes
/// it afterwards, unless a recording has taken the session meanwhile.
/// Nothing here is proven on a device.
@MainActor
final class Tones {
    private var player: AVAudioPlayer?
    private var release: Task<Void, Never>?

    /// `recording` is whether the recorder holds the session now;
    /// `canRelease` is asked before the playback session is closed.
    func play(_ tone: CueTone, recording: Bool, canRelease: @escaping @MainActor () -> Bool) {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        if !recording {
            guard (try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])) != nil else { return }
        }
        guard Self.isPrivate(session.currentRoute) else { return }
        if !recording {
            guard (try? session.setActive(true)) != nil else { return }
        }
        guard let player = try? AVAudioPlayer(data: tone.wav, fileTypeHint: AVFileType.wav.rawValue) else { return }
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

    #if os(iOS)
    /// Headphones or Bluetooth: something only the owner hears.
    static func isPrivate(_ route: AVAudioSessionRouteDescription) -> Bool {
        let ports: Set<AVAudioSession.Port> = [.headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE]
        return !route.outputs.isEmpty && route.outputs.allSatisfy { ports.contains($0.portType) }
    }
    #endif
}
