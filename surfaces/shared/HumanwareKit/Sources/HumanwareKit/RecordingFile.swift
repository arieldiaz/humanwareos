import AVFAudio
import Foundation

/// The audio of a recording while it is being made: 16-bit interleaved PCM in
/// a CAF file whose data chunk has the size -1, which the CAF format defines
/// as "runs to the end of the file". The file is therefore valid at every
/// moment. Samples are written with `write(2)` as they arrive, so a killed
/// process loses nothing it handed over, and flushed to storage about once a
/// second, which bounds what a power loss can take.
///
/// `append` is called from the audio thread; everything else from anywhere.
public final class RecordingFile: @unchecked Sendable {
    /// Seconds of audio between flushes to storage.
    public static let syncInterval: TimeInterval = 1

    public let url: URL
    /// What is on disk: 16-bit signed integer, interleaved, little-endian.
    public let format: AVAudioFormat
    private let handle: FileHandle
    private let lock = NSLock()
    private var converter: AVAudioConverter?
    private var scratch: AVAudioPCMBuffer?
    private var written: Int64 = 0
    private var unsynced: Int64 = 0
    private var failure: (any Error)?
    private var closed = false

    /// Creates the file with its header and flushes it. Mono and stereo are
    /// stored as they arrive; more channels keep the first two.
    public static func create(at url: URL, sampleRate: Double, channels: Int) throws -> RecordingFile {
        let channels = AVAudioChannelCount(min(max(channels, 1), 2))
        guard sampleRate > 0,
              let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate,
                                         channels: channels, interleaved: true)
        else { throw RecordingError.unsupportedFormat }
        guard FileManager.default.createFile(atPath: url.path, contents: CAFHeader.bytes(sampleRate: sampleRate,
                                                                                         channels: Int(channels)),
                                             attributes: RecordingStore.fileAttributes)
        else { throw RecordingError.couldNotCreate(url.lastPathComponent) }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.synchronize()
        return RecordingFile(url: url, format: format, handle: handle)
    }

    private init(url: URL, format: AVAudioFormat, handle: FileHandle) {
        self.url = url
        self.format = format
        self.handle = handle
    }

    /// Frames on disk so far.
    public var frames: Int64 { lock.withLock { written } }
    public var duration: TimeInterval { Double(frames) / format.sampleRate }
    /// The first write error, after which nothing more is written.
    public var error: (any Error)? { lock.withLock { failure } }

    /// Converts and writes one buffer from the microphone (or the test feed).
    public func append(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            guard !closed, failure == nil, buffer.frameLength > 0 else { return }
            do {
                let pcm = try convert(buffer)
                let bytes = Int(pcm.frameLength) * Int(format.streamDescription.pointee.mBytesPerFrame)
                guard let data = pcm.int16ChannelData?[0] else { throw RecordingError.unsupportedFormat }
                try handle.write(contentsOf: Data(bytesNoCopy: data, count: bytes, deallocator: .none))
                written += Int64(pcm.frameLength)
                unsynced += Int64(pcm.frameLength)
                if Double(unsynced) >= Self.syncInterval * format.sampleRate {
                    try handle.synchronize()
                    unsynced = 0
                }
            } catch {
                failure = error
            }
        }
    }

    /// Flushes and closes. The file stays valid whether or not this runs.
    public func close() throws {
        try lock.withLock {
            guard !closed else { return }
            closed = true
            defer { try? handle.close() }
            try handle.synchronize()
        }
    }

    private func convert(_ buffer: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        if buffer.format == format { return buffer }
        if converter?.inputFormat != buffer.format {
            guard buffer.format.sampleRate == format.sampleRate,
                  let made = AVAudioConverter(from: buffer.format, to: format)
            else { throw RecordingError.unsupportedFormat }
            if buffer.format.channelCount == 1, format.channelCount == 2 { made.channelMap = [0, 0] }
            if buffer.format.channelCount > 1, format.channelCount == 1 { made.channelMap = [0] }
            if buffer.format.channelCount > 2, format.channelCount == 2 { made.channelMap = [0, 1] }
            converter = made
        }
        if (scratch?.frameCapacity ?? 0) < buffer.frameLength {
            scratch = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: buffer.frameLength)
        }
        guard let converter, let scratch else { throw RecordingError.unsupportedFormat }
        try converter.convert(to: scratch, from: buffer)
        return scratch
    }

    /// Makes a file left by a killed process whole: drops a torn last frame
    /// and returns the frames that remain. Throws if this is not our CAF file.
    public static func recover(_ url: URL) throws -> (frames: Int64, sampleRate: Double) {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let head = try handle.read(upToCount: CAFHeader.size) ?? Data()
        guard let header = CAFHeader(head) else { throw RecordingError.notRecording(url.lastPathComponent) }
        let size = Int64(try handle.seekToEnd())
        let frames = max(0, size - Int64(CAFHeader.size)) / Int64(header.bytesPerFrame)
        let whole = Int64(CAFHeader.size) + frames * Int64(header.bytesPerFrame)
        if whole != size {
            try handle.truncate(atOffset: UInt64(whole))
            try handle.synchronize()
        }
        return (frames, header.sampleRate)
    }
}

public enum RecordingError: Error, Sendable, Equatable, LocalizedError {
    case unsupportedFormat
    case couldNotCreate(String)
    case notRecording(String)
    case empty
    case encodeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedFormat: "The microphone's audio format is not supported."
        case .couldNotCreate(let name): "Could not create \(name)."
        case .notRecording(let name): "\(name) is not a recording this app made."
        case .empty: "Nothing was recorded."
        case .encodeFailed(let detail): "The recording could not be prepared for sending: \(detail)"
        }
    }
}

/// The fixed 68-byte header this app writes: file header, `desc`, and an
/// open-ended `data` chunk. All fields are big-endian, as CAF requires.
struct CAFHeader {
    static let size = 68

    let sampleRate: Double
    let bytesPerFrame: Int

    static func bytes(sampleRate: Double, channels: Int) -> Data {
        var data = Data("caff".utf8)
        data += be(UInt16(1)) + be(UInt16(0))
        data += Data("desc".utf8) + be(Int64(32))
        data += be(sampleRate.bitPattern) + Data("lpcm".utf8)
        data += be(UInt32(2)) // kCAFLinearPCMFormatFlagIsLittleEndian; signed integer
        data += be(UInt32(2 * channels)) + be(UInt32(1)) + be(UInt32(channels)) + be(UInt32(16))
        data += Data("data".utf8) + be(Int64(-1)) + be(UInt32(0)) // size unknown; edit count
        return data
    }

    /// Parses a header this app wrote; nil for anything else.
    init?(_ data: Data) {
        let bytes = [UInt8](data)
        func tag(_ at: Int) -> String { String(decoding: bytes[at..<at + 4], as: UTF8.self) }
        func number(_ at: Int, _ count: Int) -> UInt64 { bytes[at..<at + count].reduce(0) { $0 << 8 | UInt64($1) } }
        guard bytes.count == Self.size, tag(0) == "caff", tag(8) == "desc", tag(28) == "lpcm", tag(52) == "data"
        else { return nil }
        sampleRate = Double(bitPattern: number(20, 8))
        bytesPerFrame = Int(number(36, 4))
        guard sampleRate > 0, bytesPerFrame > 0 else { return nil }
    }

    private static func be<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
}
