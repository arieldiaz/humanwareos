import Foundation

/// A press on a headset, in the two forms Apple documents it reaching an app.
///
/// Remote commands (`MPRemoteCommandCenter`) are the play/pause button of any
/// headset. iOS sends them to the Now Playing app, and Apple states that an
/// app whose audio session mixes with others does not qualify, so they cannot
/// be expected during a recording started with the app not in front.
///
/// The mute gesture (`AVAudioApplication`) is the press on AirPods and Beats
/// that mutes an app's microphone. iOS mutes the input itself and then tells
/// the app, which is opted in by observing the notification.
///
/// Neither is documented for an app that only records, and neither has been
/// seen on a device. See README.md.
public enum HeadsetPress: String, CaseIterable, Sendable {
    case togglePlayPause, pause, stop
    /// A bare play. Headsets send one on their own when they change Bluetooth
    /// profile, so it never ends a recording.
    case play
    case muted, unmuted

    /// Whether this ends a running recording as a normal Stop. A recording
    /// has no pause, and a muted microphone records nothing, so both mean stop.
    public var stopsRecording: Bool {
        switch self {
        case .togglePlayPause, .pause, .stop, .muted: true
        case .play, .unmuted: false
        }
    }

    /// How the Capture screen names the press that saved a recording, so the
    /// device check shows which of the two iOS delivered.
    public var notice: String {
        switch self {
        case .muted, .unmuted: "a press on the headset (mute)"
        case .togglePlayPause, .pause, .stop, .play: "a press on the headset (play/pause)"
        }
    }
}

/// Listens for headset presses only while a recording runs: `begin` when one
/// starts, `end` when it ends. One recording is stopped once, however many
/// presses arrive.
@MainActor
public final class HeadsetPressWatch {
    public typealias Deliver = @MainActor @Sendable (HeadsetPress) -> Void
    /// Starts listening and returns what stops it.
    public typealias Listen = @MainActor (@escaping Deliver) -> @MainActor () -> Void

    private let listen: Listen
    private var remove: (@MainActor () -> Void)?
    private var onStop: (@MainActor (HeadsetPress) -> Void)?

    public init(listen: @escaping Listen) { self.listen = listen }

    public var isListening: Bool { remove != nil }

    /// `onStop` is called at most once, with the press that stops the recording.
    public func begin(onStop: @escaping @MainActor (HeadsetPress) -> Void) {
        end()
        self.onStop = onStop
        remove = listen { [weak self] press in self?.received(press) }
    }

    public func end() {
        remove?()
        remove = nil
        onStop = nil
    }

    private func received(_ press: HeadsetPress) {
        guard press.stopsRecording, let onStop else { return }
        self.onStop = nil
        onStop(press)
    }
}
