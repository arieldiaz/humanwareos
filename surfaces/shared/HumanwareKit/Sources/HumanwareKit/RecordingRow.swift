import Foundation

/// One recording in a device's list, the iPhone's Capture screen or the
/// Watch's one screen: still in the recording store, or in the capture queue
/// waiting, refused, or sent within the backup window. Both devices show the
/// same states in the same words.
public struct RecordingRow: Identifiable, Equatable, Sendable {
    public enum Source: Equatable, Hashable, Sendable {
        case recording(UUID)
        case queued(UUID)
    }

    public enum State: Equatable, Sendable {
        /// Saved on this device, being prepared for the queue.
        case saved
        /// Could not be prepared or handed over yet; retried.
        case problem(String)
        /// In the queue, not yet confirmed, with the last failure if there was one.
        case waiting(String?)
        case refused(String)
        case sent

        /// What the owner reads.
        public var label: String {
            switch self {
            case .saved: "Saved on this device · preparing to send"
            case .problem(let message): "Saved on this device · not sent yet: \(message)"
            case .waiting(let error?): "Saved on this device · waiting to send (\(error))"
            case .waiting(nil): "Saved on this device · waiting to send"
            case .refused(let message): "Not sent: \(message)"
            case .sent: "Sent · kept here for \(Int(CaptureQueue.retention / 86_400)) days"
            }
        }
    }

    public let source: Source
    /// ISO 8601, as sent.
    public let capturedAt: String
    public let duration: TimeInterval?
    public let interruption: String?
    /// The microphone's name, such as "AirPods Pro", when known.
    public let microphone: String?
    public let state: State
    public let audio: URL?

    public init(source: Source, capturedAt: String, duration: TimeInterval?, interruption: String?, microphone: String?,
                state: State, audio: URL?) {
        self.source = source
        self.capturedAt = capturedAt
        self.duration = duration
        self.interruption = interruption
        self.microphone = microphone
        self.state = state
        self.audio = audio
    }

    public var id: Source { source }
    /// Not yet confirmed by the service: deleting it would lose it.
    public var isUndelivered: Bool { state != .sent }
    public var canRetry: Bool {
        switch state {
        case .problem, .waiting, .refused: true
        case .saved, .sent: false
        }
    }

    /// Recordings still in a store, then the queue's audio items, newest first.
    public static func list(recordings: [RecordingManifest], playable: (RecordingManifest) -> URL?,
                            queued: [QueuedCapture], payload: (QueuedCapture) -> URL?) -> [RecordingRow] {
        let local = recordings.map { manifest in
            RecordingRow(source: .recording(manifest.id), capturedAt: manifest.identity.capturedAt,
                         duration: manifest.duration, interruption: manifest.interruption, microphone: manifest.input?.label,
                         state: manifest.problem.map { .problem($0) } ?? .saved, audio: playable(manifest))
        }
        let items = queued.filter { $0.kind == .audio }.map { item in
            let state: State = switch item.state {
            case .pending: .waiting(item.lastError)
            case .rejected(let reason, let message): .refused(message ?? reason)
            case .delivered: .sent
            }
            return RecordingRow(source: .queued(item.id), capturedAt: item.capturedAt, duration: item.recording?.duration,
                                interruption: item.recording?.interruption, microphone: item.recording?.microphone,
                                state: state, audio: payload(item))
        }
        return (local + items).sorted { $0.capturedAt > $1.capturedAt }
    }
}
