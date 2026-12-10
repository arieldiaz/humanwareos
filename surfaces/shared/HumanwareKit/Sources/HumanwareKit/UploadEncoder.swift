import AVFAudio
import Foundation

/// Produces the media that is sent: stereo AAC, 44.1 kHz, constant 114 kbps,
/// in an M4A file (about 52 MB an hour). It runs once per recording; the
/// result is kept, so every retry sends identical bytes.
public enum UploadEncoder {
    public static let settings: [String: any Sendable] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: 44_100,
        AVNumberOfChannelsKey: 2,
        AVEncoderBitRateKey: 114_000,
        AVEncoderBitRateStrategyKey: AVAudioBitRateStrategy_Constant,
    ]

    /// Encodes `source` (any file AVAudioFile reads) into `destination`,
    /// through a temporary file renamed into place only when complete and
    /// flushed. Returns the encoded duration in seconds.
    @discardableResult
    public static func encode(_ source: URL, to destination: URL) throws -> TimeInterval {
        let input = try AVAudioFile(forReading: source)
        guard input.length > 0 else { throw RecordingError.empty }
        let temp = destination.deletingLastPathComponent()
            .appendingPathComponent(".tmp-\(UUID().uuidString).m4a", isDirectory: false)
        defer { try? FileManager.default.removeItem(at: temp) }
        do {
            try write(input, to: temp)
        } catch let error as RecordingError {
            throw error
        } catch {
            throw RecordingError.encodeFailed(error.localizedDescription)
        }
        let output = try AVAudioFile(forReading: temp)
        let expected = Double(input.length) / input.processingFormat.sampleRate
        let duration = Double(output.length) / output.processingFormat.sampleRate
        guard output.processingFormat.channelCount == 2, abs(duration - expected) < 0.05 else {
            throw RecordingError.encodeFailed("the result is \(duration) s, not \(expected) s")
        }
        try FileManager.default.setAttributes(RecordingStore.fileAttributes, ofItemAtPath: temp.path)
        let handle = try FileHandle(forUpdating: temp)
        try handle.synchronize()
        try handle.close()
        guard rename(temp.path, destination.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return duration
    }

    /// The output file is finalized when it is released at the end of this scope.
    private static func write(_ input: AVAudioFile, to url: URL) throws {
        let output = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let from = input.processingFormat, to = output.processingFormat
        guard let converter = AVAudioConverter(from: from, to: to),
              let source = AVAudioPCMBuffer(pcmFormat: from, frameCapacity: 16_384),
              let target = AVAudioPCMBuffer(pcmFormat: to, frameCapacity: 16_384)
        else { throw RecordingError.unsupportedFormat }
        if from.channelCount == 1 { converter.channelMap = [0, 0] }
        var readError: (any Error)?
        var finished = false
        while true {
            var convertError: NSError?
            let status = converter.convert(to: target, error: &convertError) { _, outStatus in
                // Reading at the end throws an empty error, so stop before it.
                if finished || input.framePosition >= input.length {
                    finished = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    try input.read(into: source)
                } catch {
                    readError = error
                }
                if source.frameLength == 0 || readError != nil {
                    finished = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                outStatus.pointee = .haveData
                return source
            }
            if let readError { throw readError }
            if let convertError { throw convertError }
            if target.frameLength > 0 { try output.write(from: target) }
            if status == .endOfStream || status == .error { break }
        }
    }
}
