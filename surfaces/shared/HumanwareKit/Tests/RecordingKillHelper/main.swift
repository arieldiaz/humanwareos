// A recording process for the kill tests: it records synthetic audio through
// the same RecordingStore and RecordingFile the app uses, reports progress on
// stdout, and waits to be killed.
//
//   RecordingKillHelper record <dir> <seconds>   record in real time, then wait
//   RecordingKillHelper stop   <dir> <seconds>   record, Stop, then wait
//   RecordingKillHelper encode <dir> <seconds>   record, Stop, encode the upload media, then wait
//   RecordingKillHelper encoding <dir> <seconds> write the audio at once, Stop, then encode
//                                                (the test kills it while encoding)
//
// Lines: "started <uptime ns>", "frames <n>" after every buffer is handed to
// the writer, then "saved <frames>", "encoding" and "encoded" where the mode does that.
import Foundation
import HumanwareKit
import SyntheticAudio

func say(_ line: String) { FileHandle.standardOutput.write(Data((line + "\n").utf8)) }
func waitToBeKilled() -> Never { while true { sleep(60) } }

let arguments = CommandLine.arguments
guard arguments.count == 4, ["record", "stop", "encode", "encoding"].contains(arguments[1]), let seconds = Double(arguments[3]) else {
    FileHandle.standardError.write(Data("usage: RecordingKillHelper record|stop|encode|encoding <dir> <seconds>\n".utf8))
    exit(2)
}
let mode = arguments[1]
let directory = URL(fileURLWithPath: arguments[2], isDirectory: true)
let store = RecordingStore(directory: directory)
let identity = CaptureIdentity(capturedAt: Date(), device: CaptureDevice(name: "Kill Test", model: "Mac"), client: "kill-test",
                               context: nil)
let tone = SyntheticTone()
let file = try await store.begin(identity, sampleRate: SyntheticTone.sampleRate, channels: 2)
try await store.markRecording(identity.id)

// Like a microphone: a 100 ms buffer is handed over once it has been "spoken".
let chunk: Int64 = 4_410
let total = Int64(seconds * SyntheticTone.sampleRate)
let start = DispatchTime.now().uptimeNanoseconds
say("started \(start)")
var written: Int64 = 0
while written < total {
    // A long note, written as fast as the disk takes it.
    if mode == "encoding" {
        let count = min(Int64(441_000), total - written)
        file.append(tone.frames(from: written, count: Int(count)))
        written += count
        continue
    }
    let spoken = Int64(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9 * SyntheticTone.sampleRate)
    guard written + chunk <= spoken else { usleep(2_000); continue }
    let count = min(chunk, total - written)
    file.append(tone.frames(from: written, count: Int(count)))
    if let error = file.error { FileHandle.standardError.write(Data("write failed: \(error)\n".utf8)); exit(1) }
    written += count
    say("frames \(written)")
}
if mode == "record" { waitToBeKilled() }

let saved = try await store.finish(identity.id, file: file)
say("saved \(Int64(((saved?.duration ?? 0) * SyntheticTone.sampleRate).rounded()))")
if mode == "encode" || mode == "encoding" {
    if mode == "encoding" { say("encoding") }
    let key = identity.sequenceKey
    try UploadEncoder.encode(store.audioURL(key), to: store.mediaURL(key))
    say("encoded")
}
waitToBeKilled()
