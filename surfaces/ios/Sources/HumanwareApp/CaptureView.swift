import AVFoundation
import HumanwareKit
import HumanwareShared
import PhotosUI
import SwiftUI

/// Actions: every capture on one page. A note field, then Voice, and under it
/// Photo, Meal, Library and Note. Everything goes to the inbox. A photo, chosen
/// or taken, stops at `PhotoComposer` for its mark, time and note before it is
/// sent. A quick action (`CaptureAction`) opens this page already doing one of
/// these.
public struct CaptureView: View {
    @Bindable var center: CaptureCenter
    let player: RecordingPlayer
    /// What a quick action asked for; taken, set back to nil, and done.
    @Binding var action: CaptureAction?
    let openSettings: () -> Void
    @FocusState private var typing: Bool
    @State private var text = ""
    @State private var picked: PhotosPickerItem?
    @State private var camera: CameraRequest?
    /// A photo just taken, held until the camera has closed.
    @State private var taken: PhotoDraft?
    @State private var draft: PhotoDraft?
    @State private var choosingPhoto = false
    @State private var starting = false
    @State private var problem: String?
    @State private var recordingVideo = false

    init(center: CaptureCenter, player: RecordingPlayer, action: Binding<CaptureAction?> = .constant(nil),
                openSettings: @escaping () -> Void = {}) {
        self.center = center
        self.player = player
        _action = action
        self.openSettings = openSettings
    }

    private var recorder: VoiceRecorder { center.recorder }

    public var body: some View {
        NavigationStack {
            ScrollView { actions }
            .navigationTitle("Actions")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .task { await center.refresh() }
            .onChange(of: action, initial: true) { _, requested in
                guard let requested else { return }
                action = nil
                perform(requested)
            }
            .sheet(item: $draft) { photo in
                PhotoComposer(draft: photo, destination: "your inbox", canDictate: !recorder.isRecording) { edited, send in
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
            .fullScreenCover(isPresented: $recordingVideo) {
                VideoSessionView(center: center.video) { recordingVideo = false }
            }
            #endif
            .photosPicker(isPresented: $choosingPhoto, selection: $picked, matching: .images)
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

    /// The page: one line of state when there is something to say, the note
    /// field, Voice across the top, and the other captures two to a row.
    private var actions: some View {
        VStack(spacing: 12) {
            captureStatus
            HStack(spacing: 10) {
                TextField("Type a note", text: $text, axis: .vertical).lineLimit(1...4).textFieldStyle(.roundedBorder)
                    .focused($typing)
                if typing || !text.isEmpty {
                    Button("Send", systemImage: "arrow.up.circle.fill") { sendText() }
                        .labelStyle(.iconOnly).font(.title).disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            voiceTile
            Grid(horizontalSpacing: 12, verticalSpacing: 12) {
                #if os(iOS)
                GridRow {
                    CaptureTile(symbol: CaptureAction.photo.symbol, title: CaptureAction.photo.shortTitle, label: CaptureAction.photo.title) {
                        camera = CameraRequest(mark: nil)
                    }
                    CaptureTile(symbol: CaptureAction.meal.symbol, title: CaptureAction.meal.shortTitle, label: CaptureAction.meal.title) {
                        camera = CameraRequest(mark: .meal)
                    }
                }
                #endif
                GridRow {
                    CaptureTile(symbol: "photo.on.rectangle", title: "Library", label: "Choose a photo from the library") { choosingPhoto = true }
                    CaptureTile(symbol: CaptureAction.note.symbol, title: CaptureAction.note.shortTitle, label: CaptureAction.note.title) {
                        typing = true
                    }
                }
                #if os(iOS)
                // A video session is its own screen; the microphone is the camera's while it records.
                GridRow {
                    CaptureTile(symbol: "video", title: "Video session", label: "Record a video session on a tripod") {
                        if recorder.isRecording {
                            problem = "Stop the voice recording first."
                        } else {
                            typing = false
                            recordingVideo = true
                        }
                    }
                    .gridCellColumns(2)
                }
                #endif
            }
        }
        .padding()
    }

    /// Three states that never look alike. A tap shows "starting" in the same
    /// frame, before the microphone is asked for; "recording" appears only once
    /// audio is being saved: the tile turns red with a ring, and the line above
    /// counts tenths of a second that move from the first frame, so there is
    /// never a still second to wonder about.
    private var voiceTile: some View {
        let live = recorder.isRecording
        return Button(action: toggleRecording) {
            Group {
                if starting && !live {
                    ProgressView().tint(.white).frame(maxWidth: .infinity, minHeight: CaptureTile.height)
                } else {
                    TileFace(symbol: live ? "stop.fill" : "mic.fill", title: live ? "Stop" : CaptureAction.voice.shortTitle)
                }
            }
            .foregroundStyle(.white)
            .background(live ? Color.red : Color.accentColor.opacity(starting ? 0.5 : 1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay { if live { RecordingPulse() } }
        }
        .buttonStyle(.plain)
        .disabled(starting)
        .accessibilityLabel(live ? "Stop and save" : starting ? "Starting" : "Record a voice note")
    }

    /// One line, only when there is something to say: the recording's clock,
    /// what is waiting to send, or that this device cannot send.
    @ViewBuilder private var captureStatus: some View {
        if let startedAt = recorder.startedAt {
            // Elapsed time from when the microphone started, so it is right after the screen was off.
            HStack(spacing: 8) {
                Text("Recording. Go ahead.").foregroundStyle(.red)
                Spacer()
                TimelineView(.periodic(from: startedAt, by: 0.1)) { moment in
                    Text(ElapsedClock.text(moment.date.timeIntervalSince(startedAt))).monospacedDigit().font(.title3)
                }
            }
            .font(.footnote)
        } else if starting {
            statusLine("Starting the microphone…", symbol: "mic")
        } else if center.status == .needsEnrollment {
            Button("This device is not enrolled. Open Settings to scan a code.", systemImage: "key.slash", action: openSettings)
                .font(.footnote).frame(maxWidth: .infinity, alignment: .leading)
        } else if !center.refusedNotes.isEmpty {
            Button("\(center.refusedNotes.count) not sent. See Settings.", systemImage: "exclamationmark.triangle", action: openSettings)
                .font(.footnote).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading)
        } else if center.status == .waiting {
            statusLine("\(center.pending.count) waiting. They send when the connection returns.", symbol: "clock")
        } else if center.status == .sending, !center.pending.isEmpty {
            statusLine("Sending \(center.pending.count)…", symbol: "arrow.up.circle")
        } else if let notice = center.notice {
            statusLine(notice, symbol: "checkmark.circle")
        }
    }

    private func statusLine(_ text: String, symbol: String) -> some View {
        Label(text, systemImage: symbol).font(.footnote).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Does what a quick action asked. A photo in the composer or a camera
    /// already open stays as it is: the app just comes forward on it.
    private func perform(_ action: CaptureAction) {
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

/// A tile's face: a symbol over one word, as on the Home Screen widget.
private struct TileFace: View {
    let symbol: String
    let title: String

    var body: some View {
        VStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 24, weight: .semibold))
            Text(title).font(.caption.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, minHeight: CaptureTile.height)
    }
}

/// One of the captures under the voice tile.
private struct CaptureTile: View {
    static let height: CGFloat = 84
    let symbol: String
    let title: String
    let label: String
    let run: () -> Void

    var body: some View {
        Button(action: run) {
            TileFace(symbol: symbol, title: title)
                .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .accessibilityLabel(label)
    }
}

/// A ring that leaves the voice tile about once a second while the
/// microphone is live. With Reduce Motion on it stays still; the clock's
/// tenths still move.
private struct RecordingPulse: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var out = false

    var body: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.red, lineWidth: 3)
            .scaleEffect(out ? 1.18 : 1).opacity(out ? 0 : 0.8)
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
        interruption.map { "Interrupted: \($0) " + state.label } ?? state.label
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

extension QueuedCapture {
    /// The service's own short explanation, for example "Not sent: too large".
    var rejectionMessage: String {
        if case .rejected(let reason, let message) = state { return message ?? "Not sent: \(reason)" }
        return ""
    }
}
