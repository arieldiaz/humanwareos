import AVFoundation
import HumanwareKit
import HumanwareShared
import PhotosUI
import SwiftUI

/// The Capture screen: opens ready to record, with text, photo, camera and
/// meal beside it, and below, the recordings this device holds. A switch picks
/// the context; the default is the inbox. A photo, chosen or taken, stops at
/// `PhotoComposer` for its mark, time and note before it is sent. A quick
/// action (`CaptureAction`) opens it already doing one of these.
public struct CaptureView: View {
    @Bindable var center: CaptureCenter
    /// What a quick action asked for; taken, set back to nil, and done.
    @Binding var action: CaptureAction?
    /// An action that arrived while the Device sheet was open, done once it has closed.
    @State private var deferred: CaptureAction?
    @FocusState private var typing: Bool
    @State private var player = RecordingPlayer()
    @State private var text = ""
    @State private var picked: PhotosPickerItem?
    @State private var camera: CameraRequest?
    /// A photo just taken, held until the camera has closed.
    @State private var taken: PhotoDraft?
    @State private var draft: PhotoDraft?
    @State private var showingEnrollment = false
    @State private var starting = false
    @State private var problem: String?
    @Environment(\.colorScheme) private var scheme

    public init(center: CaptureCenter, action: Binding<CaptureAction?> = .constant(nil)) {
        self.center = center
        _action = action
    }

    private var recorder: VoiceRecorder { center.recorder }

    private var tint: Color {
        center.contexts.first { $0.id == center.context }?.color(scheme) ?? .accentColor
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if !center.contexts.isEmpty {
                    Picker("Context", selection: $center.context) {
                        Text("Inbox").tag(String?.none)
                        ForEach(center.contexts) { Text($0.label).tag(String?.some($0.id)) }
                    }
                    .pickerStyle(.segmented)
                    .disabled(recorder.isRecording)
                }
                recordButton
                HStack(spacing: 12) {
                    TextField("Type a note", text: $text, axis: .vertical).lineLimit(1...4).textFieldStyle(.roundedBorder)
                        .focused($typing)
                    Button("Send", systemImage: "arrow.up.circle.fill") { sendText() }
                        .labelStyle(.iconOnly).font(.title).disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                HStack(spacing: 24) {
                    PhotosPicker(selection: $picked, matching: .images) { Label("Photo", systemImage: "photo") }
                    #if os(iOS)
                    Button("Camera", systemImage: "camera") { camera = CameraRequest(mark: nil) }
                    Button("Meal", systemImage: CaptureMark.meal.symbol) { camera = CameraRequest(mark: .meal) }
                    #endif
                }
                QueueStatusView(center: center, showingEnrollment: $showingEnrollment)
                RecordingList(center: center, player: player)
            }
            .padding([.horizontal, .top])
            .tint(tint)
            .navigationTitle("Capture")
            .toolbar { Button("Device", systemImage: "key") { showingEnrollment = true } }
            .sheet(isPresented: $showingEnrollment, onDismiss: { if let next = deferred { deferred = nil; perform(next) } }) {
                EnrollmentView(center: center)
            }
            .onChange(of: action, initial: true) { _, requested in
                guard let requested else { return }
                action = nil
                perform(requested)
            }
            .sheet(item: $draft) { photo in
                PhotoComposer(draft: photo, destination: destination, canDictate: !recorder.isRecording) { edited, send in
                    draft = nil
                    if send {
                        Task { await sendPhoto(edited) }
                    } else if text.isEmpty {
                        text = edited.note // cancelling keeps the words
                    }
                }
            }
            #if os(iOS)
            // The composer opens only once the camera has closed: a sheet asked for while another is closing is dropped.
            .fullScreenCover(item: $camera, onDismiss: { draft = taken; taken = nil }) { request in
                CameraPicker { data in
                    if let data { taken = compose(data, takenAt: Date(), mark: request.mark) }
                    camera = nil
                }.ignoresSafeArea()
            }
            #endif
            .alert("Capture", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(problem ?? "") }
            .onChange(of: picked) { _, item in
                guard let item else { return }
                picked = nil
                Task {
                    // The picker is still closing when a small photo has loaded, and a sheet asked for
                    // then can be dropped; it has no "closed" signal, so its animation is waited out.
                    async let closed: Void? = try? Task.sleep(for: .milliseconds(600))
                    let data = try? await item.loadTransferable(type: Data.self)
                    _ = await closed
                    guard let data else { problem = "That photo could not be read."; return }
                    // A photo from the library is filed at the time it was taken, when it says.
                    draft = compose(data, takenAt: PhotoTimestamp.takenAt(data) ?? Date(), mark: nil)
                }
            }
        }
    }

    /// Three states that never look alike. A tap shows "starting" in the same
    /// frame, before the microphone is asked for; "recording" appears only once
    /// audio is being saved, with a ring and tenths of a second that move from
    /// the first frame, so there is never a still second to wonder about.
    private var recordButton: some View {
        let live = recorder.isRecording
        return VStack(spacing: 12) {
            Button(action: toggleRecording) {
                Group {
                    if starting && !live {
                        ProgressView().controlSize(.large).tint(.white)
                    } else {
                        Image(systemName: live ? "stop.fill" : "mic.fill").font(.system(size: 48))
                    }
                }
                .frame(width: 132, height: 132)
                .background(live ? Color.red : tint.opacity(starting ? 0.5 : 1), in: Circle()).foregroundStyle(.white)
                .overlay { if live { RecordingPulse() } }
            }
            .buttonStyle(.plain)
            .disabled(starting)
            .accessibilityLabel(live ? "Stop and save" : starting ? "Starting" : "Record")
            if let startedAt = recorder.startedAt {
                // Elapsed time from when the microphone started, so it is right after the screen was off.
                TimelineView(.periodic(from: startedAt, by: 0.1)) { moment in
                    Text(ElapsedClock.text(moment.date.timeIntervalSince(startedAt))).monospacedDigit().font(.title3)
                }
                Text("Recording. Go ahead.").font(.footnote).foregroundStyle(.red)
            } else if starting {
                Text("Starting the microphone…").font(.footnote).foregroundStyle(.secondary)
            } else {
                Text("Stopping saves it on this device, then sends it.").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    /// Does what a quick action asked. A photo in the composer or a camera
    /// already open stays as it is: the app just comes forward on it.
    private func perform(_ action: CaptureAction) {
        if showingEnrollment {
            // A sheet asked for while another is closing is dropped, so this waits for the close.
            deferred = action
            showingEnrollment = false
            return
        }
        switch action {
        case .voice:
            if !recorder.isRecording { toggleRecording() }
        case .note:
            if draft == nil, camera == nil { typing = true }
        case .photo, .meal:
            #if os(iOS)
            guard draft == nil, camera == nil, taken == nil else { return }
            typing = false
            camera = CameraRequest(mark: action == .meal ? .meal : nil)
            #endif
        }
    }

    private func toggleRecording() {
        if recorder.isRecording {
            Task { await center.stopRecording() }
            return
        }
        starting = true
        player.stop()
        Task {
            defer { starting = false }
            do {
                try await center.startRecording()
            } catch {
                problem = (error as? LocalizedError)?.errorDescription ?? "Recording could not start."
            }
        }
    }

    private func sendText() {
        let note = text.trimmingCharacters(in: .whitespacesAndNewlines)
        text = ""
        Task { await center.capture(.note(note)) }
    }

    /// Where an unmarked photo goes, for the composer.
    private var destination: String {
        center.contexts.first { $0.id == center.context }?.label ?? "your inbox"
    }

    /// Photos are sent as JPEG so every agent can read them; whatever was typed starts the note.
    private func compose(_ data: Data, takenAt: Date, mark: CaptureMark?) -> PhotoDraft {
        let note = text.trimmingCharacters(in: .whitespacesAndNewlines)
        text = ""
        return PhotoDraft(data: PhotoEncoder.jpeg(data) ?? data, takenAt: takenAt, mark: mark, note: note)
    }

    private func sendPhoto(_ photo: PhotoDraft) async {
        let note = photo.note.trimmingCharacters(in: .whitespacesAndNewlines)
        await center.capture(.file(photo.data, fileName: "Photo.jpg"), note: note.isEmpty ? nil : note,
                             mark: photo.mark, capturedAt: min(photo.takenAt, Date()))
    }
}

/// A ring that leaves the record button about once a second while the
/// microphone is live. With Reduce Motion on it stays still; the clock's
/// tenths still move.
private struct RecordingPulse: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var out = false

    var body: some View {
        Circle().stroke(Color.red, lineWidth: 4)
            .scaleEffect(out ? 1.3 : 1).opacity(out ? 0 : 0.8)
            .allowsHitTesting(false)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeOut(duration: 1.1).repeatForever(autoreverses: false)) { out = true }
            }
    }
}

/// The recordings this device holds: saved, waiting, refused, or sent within
/// the backup window. Play, retry, and delete with a warning; nothing more.
struct RecordingList: View {
    @Bindable var center: CaptureCenter
    let player: RecordingPlayer
    @State private var deleting: RecordingRow?

    var body: some View {
        List(center.recordingRows) { row in
            HStack(spacing: 12) {
                if let audio = row.audio {
                    Button(player.playing == audio ? "Stop" : "Play", systemImage: player.playing == audio ? "stop.circle" : "play.circle") {
                        player.toggle(audio)
                    }
                    .labelStyle(.iconOnly).font(.title2).buttonStyle(.borderless)
                    .disabled(center.recorder.isRecording)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.title).font(.subheadline)
                    Text(row.detail).font(.caption).foregroundStyle(row.isWarning ? .orange : .secondary)
                }
                Spacer()
                if row.canRetry {
                    Button("Retry", systemImage: "arrow.clockwise") { Task { await center.retry(row) } }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
            .swipeActions {
                if row.isUndelivered {
                    Button("Delete", role: .destructive) { deleting = row }
                }
            }
        }
        .listStyle(.plain)
        .overlay {
            if center.recordingRows.isEmpty {
                Text("Recordings stay on this device until your inbox has them, and for 30 days after.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
        .confirmationDialog("Delete this recording?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { row in
            Button("Delete Recording", role: .destructive) {
                if player.playing == row.audio { player.stop() }
                Task { await center.delete(row.source) }
            }
            Button("Keep", role: .cancel) {}
        } message: { _ in
            Text("It has not reached your inbox. Deleting removes the only copy, and it cannot be recovered.")
        }
    }
}

extension RecordingRow {
    var title: String {
        let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(capturedAt)
        let when = date?.formatted(date: .abbreviated, time: .shortened) ?? capturedAt
        let length = duration.map { Duration.seconds($0.rounded()).formatted(.time(pattern: $0 >= 3600 ? .hourMinuteSecond : .minuteSecond)) }
        return ([when, length, microphone] as [String?]).compactMap { $0 }.joined(separator: " · ")
    }

    var detail: String {
        let state = switch self.state {
        case .saved: "Saved on this device · preparing to send"
        case .problem(let message): "Saved on this device · not sent yet: \(message)"
        case .waiting(let error?): "Saved on this device · waiting to send (\(error))"
        case .waiting(nil): "Saved on this device · waiting to send"
        case .refused(let message): "Not sent: \(message)"
        case .sent: "Sent · kept here for 30 days"
        }
        return interruption.map { "Interrupted: \($0) " + state } ?? state
    }

    var isWarning: Bool {
        switch state {
        case .problem, .refused: true
        default: interruption != nil
        }
    }
}

/// Plays one recording at a time.
@MainActor @Observable
final class RecordingPlayer: NSObject, AVAudioPlayerDelegate {
    private(set) var playing: URL?
    @ObservationIgnored private var player: AVAudioPlayer?

    func toggle(_ url: URL) {
        if playing == url { stop(); return }
        stop()
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
        // A queued recording's file is named `.payload`; say what it holds.
        let hint = url.pathExtension == "payload" ? AVFileType.m4a.rawValue : nil
        guard let player = try? AVAudioPlayer(contentsOf: url, fileTypeHint: hint) else { return }
        player.delegate = self
        player.play()
        self.player = player
        playing = url
    }

    func stop() {
        player?.stop()
        player = nil
        playing = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.stop() }
    }
}

/// What is waiting and whether this device can send; captures other than
/// recordings that were refused, each removable after a warning.
struct QueueStatusView: View {
    @Bindable var center: CaptureCenter
    @Binding var showingEnrollment: Bool
    @State private var removing: QueuedCapture?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch center.status {
            case .needsEnrollment:
                Button("This device is not enrolled. Scan a code to send.", systemImage: "key.slash") { showingEnrollment = true }
            case .sending where !center.pending.isEmpty:
                Label("Sending \(center.pending.count)…", systemImage: "arrow.up.circle")
            case .waiting:
                Label("\(center.pending.count) waiting. They send when the connection returns.", systemImage: "clock")
            default:
                if let notice = center.notice { Label(notice, systemImage: "checkmark.circle").foregroundStyle(.secondary) }
            }
            ForEach(center.refusedNotes) { item in
                HStack {
                    Label(item.rejectionMessage, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    Spacer()
                    Button("Remove") { removing = item }
                }
            }
        }
        .font(.footnote)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { await center.refresh() }
        .confirmationDialog("Remove this capture?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { item in
            Button("Remove", role: .destructive) { Task { await center.delete(.queued(item.id)) } }
            Button("Keep", role: .cancel) {}
        } message: { _ in
            Text("It was not accepted by your inbox. Removing deletes it from this device.")
        }
    }
}

extension QueuedCapture {
    /// The service's own short explanation, for example "Not sent: too large".
    var rejectionMessage: String {
        if case .rejected(let reason, let message) = state { return message ?? "Not sent: \(reason)" }
        return ""
    }
}
