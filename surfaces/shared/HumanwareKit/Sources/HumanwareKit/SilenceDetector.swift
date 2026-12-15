import AVFAudio
import Foundation

/// Decides when a recording has heard no speech for `limit` seconds. It is a
/// value with no side effects: the recorder's tap feeds it each buffer and
/// stops the recording, as a normal Stop, once `isElapsed` is true.
///
/// The audio is measured in 50 ms frames. A frame is speech when it is louder
/// than the noise floor by `margin` and louder than `gate`. The floor follows
/// the quietest frames at once and rises slowly (`floorRise`) otherwise, so a
/// steady background (street, fan, car) becomes the floor within seconds and
/// stops counting as speech, while the gaps between words keep the floor
/// under a speaking voice. Any speech frame restarts the count.
public struct SilenceDetector: Sendable, Equatable {
    /// Seconds with no speech after which the recording stops.
    public static let limit: TimeInterval = 60

    static let frameSeconds: TimeInterval = 0.05
    /// Decibels above the noise floor that count as speech.
    static let margin: Float = 12
    /// Nothing quieter than this (dBFS) counts as speech.
    static let gate: Float = -55
    /// Decibels per second the floor rises while the audio is louder than it.
    static let floorRise: Float = 3
    /// The quietest level considered (dBFS); digital silence is clamped here.
    static let quietest: Float = -100

    /// Seconds since the last speech (or since the start).
    public private(set) var silence: TimeInterval = 0
    private(set) var floor: Float?
    private var squares: Double = 0
    private var samples = 0
    private var carried = 0

    public init() {}

    public var isElapsed: Bool { silence >= Self.limit }

    /// Feeds one buffer as the microphone delivers it (32-bit float or 16-bit
    /// integer, any rate, any channel count) and returns `isElapsed`.
    @discardableResult
    public mutating func observe(_ buffer: AVAudioPCMBuffer) -> Bool {
        let format = buffer.format
        let channels = Int(format.channelCount), frames = Int(buffer.frameLength)
        let perFrame = max(1, Int(format.sampleRate * Self.frameSeconds))
        guard channels > 0, frames > 0 else { return isElapsed }
        let interleaved = format.isInterleaved
        func sample(_ frame: Int, _ channel: Int) -> Double {
            if let data = buffer.floatChannelData {
                return Double(interleaved ? data[0][frame * channels + channel] : data[channel][frame])
            }
            if let data = buffer.int16ChannelData {
                return Double(interleaved ? data[0][frame * channels + channel] : data[channel][frame]) / 32_768
            }
            return 0
        }
        for frame in 0..<frames {
            for channel in 0..<channels {
                let value = sample(frame, channel)
                squares += value * value
            }
            samples += channels
            carried += 1
            if carried == perFrame {
                let rms = (squares / Double(samples)).squareRoot()
                observe(level: Float(20 * log10(max(rms, 1e-10))), seconds: Self.frameSeconds)
                squares = 0; samples = 0; carried = 0
            }
        }
        return isElapsed
    }

    /// One frame's level in dBFS. The whole decision is here.
    mutating func observe(level: Float, seconds: TimeInterval) {
        let level = max(level, Self.quietest)
        let floor = min(self.floor.map { $0 + Self.floorRise * Float(seconds) } ?? level, level)
        self.floor = floor
        let speech = level > Self.gate && level > floor + Self.margin
        silence = speech ? 0 : silence + seconds
    }
}

/// A `SilenceDetector` shared between the audio thread, which feeds it, and
/// the recorder's watchdog, which reads it.
final class SilenceWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var detector = SilenceDetector()

    func observe(_ buffer: AVAudioPCMBuffer) { lock.withLock { _ = detector.observe(buffer) } }
    var isElapsed: Bool { lock.withLock { detector.isElapsed } }
}
