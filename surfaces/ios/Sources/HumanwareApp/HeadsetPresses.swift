import Foundation
import HumanwareShared
#if os(iOS)
import AVFAudio
import MediaPlayer
#endif

extension HeadsetPressWatch {
    /// The watch the app uses: both documented forms of a press, registered
    /// while a recording runs and removed when it ends. No Now Playing
    /// information is published and nothing is played to attract the presses;
    /// whether iOS delivers either one to a recording is for the device check.
    static func system() -> HeadsetPressWatch {
        #if os(iOS)
        HeadsetPressWatch { deliver in
            let center = MPRemoteCommandCenter.shared()
            let commands: [(MPRemoteCommand, HeadsetPress)] = [
                (center.togglePlayPauseCommand, .togglePlayPause), (center.pauseCommand, .pause), (center.stopCommand, .stop),
            ]
            let targets = commands.map { command, press in (command, target(on: command, press, deliver)) }
            // iOS mutes the app's input on the gesture and leaves it muted: a
            // mute left from an earlier press would make this recording silent.
            unmute()
            let observer = observeMute(deliver)
            return {
                targets.forEach { command, target in command.removeTarget(target) }
                NotificationCenter.default.removeObserver(observer)
                unmute()
            }
        }
        #else
        HeadsetPressWatch { _ in {} }
        #endif
    }

    #if os(iOS)
    private static func unmute() {
        let application = AVAudioApplication.shared
        if application.isInputMuted { try? application.setInputMuted(false) }
    }

    /// The system calls these handlers on threads of its own. Written inside
    /// a main-actor closure they would be bound to the main actor and Swift
    /// would stop the process when one ran elsewhere, so they are made here,
    /// outside any actor.
    private nonisolated static func target(on command: MPRemoteCommand, _ press: HeadsetPress, _ deliver: @escaping Deliver) -> Any {
        command.addTarget { _ in
            Task { @MainActor in deliver(press) }
            return .success
        }
    }

    private nonisolated static func observeMute(_ deliver: @escaping Deliver) -> any NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: AVAudioApplication.inputMuteStateChangeNotification,
                                               object: nil, queue: nil) { note in
            let muted = note.userInfo?[AVAudioApplication.muteStateKey] as? Bool ?? false
            Task { @MainActor in deliver(muted ? .muted : .unmuted) }
        }
    }
    #endif
}
