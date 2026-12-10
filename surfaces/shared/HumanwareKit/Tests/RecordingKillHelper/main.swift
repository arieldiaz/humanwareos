// A recording process for the kill tests: it records synthetic audio through
// the same RecordingStore and RecordingFile the app uses, reports progress on
// stdout, and waits to be killed.
//
//   RecordingKillHelper record <dir> <seconds>   record in real time, then wait
//   RecordingKillHelper stop   <dir> <seconds>   record, Stop, then wait
//   RecordingKillHelper encode <dir> <seconds>   record, Stop, encode the upload media, then wait
//   RecordingKillHelper encoding <dir> <seconds> write the audio at once, Stop, then encode
//                                                (the test kills it while encoding)
//   RecordingKillHelper transfer <dir> <seconds> record as the Watch, Stop, hand over to the
//                                                outbox beside <dir>, queue the transfer, then wait
//
// Lines: "started <uptime ns>", "frames <n>" after every buffer is handed to
// the writer, then "saved <frames>", "encoding", "encoded" and "transferred" where the mode
// does that. In transfer mode the "system" carrying the file is the directory
// `wire` beside <dir>: the file and its transfer, as WatchConnectivity would
// hold them for the phone.
import Foundation
import HumanwareKit
import SyntheticAudio

func say(_ line: String) { FileHandle.standardOutput.write(Data((line + "\n").utf8)) }
func waitToBeKilled() -> Never { while true { sleep(60) } }

let arguments = CommandLine.arguments
guard arguments.count == 4, ["record", "stop", "encode", "encoding", "transfer"].contains(arguments[1]), let seconds = Double(arguments[3]) else {
    FileHandle.standardError.write(Data("usage: RecordingKillHelper record|stop|encode|encoding|transfer <dir> <seconds>\n".utf8))
    exit(2)
}
let mode = arguments[1]
let directory = URL(fileURLWithPath: arguments[2], isDirectory: true)
let store = RecordingStore(directory: directory)
let device = mode == "transfer" ? CaptureDevice(name: "Kill Test Watch", model: "Apple Watch")
                                : CaptureDevice(name: "Kill Test", model: "Mac")
let identity = CaptureIdentity(capturedAt: Date(), device: device, client: mode == "transfer" ? "watchos-kill-test" : "kill-test",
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
if mode == "transfer" {
    let parent = directory.deletingLastPathComponent()
    let outbox = WatchOutbox(directory: parent.appendingPathComponent("outbox"),
                             link: WireLink(directory: parent.appendingPathComponent("wire")))
    _ = await store.reconcile(into: outbox, device: device, client: "watchos-kill-test")
    say("transferred")
}
waitToBeKilled()

/// Holds a transfer as the system would: a copy of the file and its transfer record.
struct WireLink: WatchFileLink {
    let directory: URL
    func transfer(_ file: URL, _ transfer: WatchTransfer) async -> Bool {
        let key = transfer.identity.sequenceKey
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? FileManager.default.copyItem(at: file, to: directory.appendingPathComponent(key + ".m4a"))
        try? JSONEncoder().encode(transfer).write(to: directory.appendingPathComponent(key + ".json"), options: .atomic)
        return true
    }
    func outstanding() async -> Set<String> { [] }
}
