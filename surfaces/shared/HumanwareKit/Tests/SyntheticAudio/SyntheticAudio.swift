import AVFAudio
import Foundation

/// Stereo test audio whose content identifies its position: during second n
/// the left channel is a tone of `frequency(n)` and the right one of 1.5 times
/// that. Every sample is an exact 16-bit value, so audio read back from a
/// recording can be compared frame for frame with what was written: a gap or
/// a repeat anywhere shows up as a mismatch.
public final class SyntheticTone {
    public static let sampleRate = 44_100.0
    public static let framesPerSecond = 44_100
    public static var format: AVAudioFormat { AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)! }

    /// One second of each of the 16 tones, as the microphone delivers audio:
    /// 32-bit float, one buffer per channel.
    private let seconds: [AVAudioPCMBuffer]

    public init() {
        seconds = (0..<16).map { step in
            let buffer = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: AVAudioFrameCount(Self.framesPerSecond))!
            buffer.frameLength = buffer.frameCapacity
            for channel in 0..<2 {
                let samples = buffer.floatChannelData![channel]
                for frame in 0..<Self.framesPerSecond {
                    samples[frame] = Float(Self.value(step: step, channel: channel, offset: frame)) / 32_768
                }
            }
            return buffer
        }
    }

    public static func frequency(second: Int64, channel: Int = 0) -> Double {
        (220 + 55 * Double(second % 16)) * (channel == 0 ? 1 : 1.5)
    }

    /// The 16-bit sample at an absolute frame.
    public static func sample(frame: Int64, channel: Int) -> Int16 {
        let second = frame / Int64(framesPerSecond)
        return value(step: Int(second % 16), channel: channel, offset: Int(frame % Int64(framesPerSecond)))
    }

    private static func value(step: Int, channel: Int, offset: Int) -> Int16 {
        let hz = frequency(second: Int64(step), channel: channel)
        return Int16((sin(2 * .pi * hz * Double(offset) / sampleRate) * 16_000).rounded())
    }

    /// The whole of second n, shared: do not modify.
    public func second(_ n: Int64) -> AVAudioPCMBuffer { seconds[Int(n % 16)] }

    /// `count` frames starting at absolute frame `start`, in a new buffer.
    public func frames(from start: Int64, count: Int) -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: AVAudioFrameCount(count))!
        buffer.frameLength = AVAudioFrameCount(count)
        var done = 0
        while done < count {
            let frame = start + Int64(done)
            let offset = Int(frame % Int64(Self.framesPerSecond))
            let run = min(count - done, Self.framesPerSecond - offset)
            let source = second(frame / Int64(Self.framesPerSecond))
            for channel in 0..<2 {
                (buffer.floatChannelData![channel] + done)
                    .update(from: source.floatChannelData![channel] + offset, count: run)
            }
            done += run
        }
        return buffer
    }

    /// Reads a 16-bit file back and returns the first frame that differs from
    /// the tone, or nil if all `frames` match.
    public static func firstMismatch(in url: URL, frames: Int64) throws -> Int64? {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 65_536)!
        var position: Int64 = 0
        while position < frames {
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(65_536, frames - position)))
            guard buffer.frameLength > 0 else { return position }
            let samples = buffer.int16ChannelData![0]
            for i in 0..<Int(buffer.frameLength) {
                let frame = position + Int64(i)
                if samples[2 * i] != sample(frame: frame, channel: 0) || samples[2 * i + 1] != sample(frame: frame, channel: 1) {
                    return frame
                }
            }
            position += Int64(buffer.frameLength)
        }
        return nil
    }

    /// The tone's frequency in a window of a decoded (possibly lossy) file,
    /// estimated from zero crossings.
    public static func measuredFrequency(in url: URL, at seconds: Double, channel: Int, window: Double = 0.5) throws -> Double {
        let file = try AVAudioFile(forReading: url)
        let rate = file.processingFormat.sampleRate
        file.framePosition = AVAudioFramePosition(seconds * rate)
        let count = AVAudioFrameCount(window * rate)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count)!
        try file.read(into: buffer, frameCount: count)
        let samples = buffer.floatChannelData![min(channel, Int(file.processingFormat.channelCount) - 1)]
        var crossings = 0
        for i in 1..<Int(buffer.frameLength) where (samples[i - 1] < 0) != (samples[i] < 0) { crossings += 1 }
        return Double(crossings) / 2 / (Double(buffer.frameLength) / rate)
    }
}
