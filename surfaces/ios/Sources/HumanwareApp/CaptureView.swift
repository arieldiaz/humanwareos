import HumanwareKit
import HumanwareShared
import PhotosUI
import SwiftUI

/// The Capture screen: opens ready to record, with text, photo and camera
/// beside it. A switch picks the context; the default is the inbox.
public struct CaptureView: View {
    @Bindable var center: CaptureCenter
    @State private var recorder = AudioRecorder()
    @State private var text = ""
    @State private var picked: PhotosPickerItem?
    @State private var showingCamera = false
    @State private var showingEnrollment = false
    @State private var problem: String?
    @Environment(\.colorScheme) private var scheme

    public init(center: CaptureCenter) { self.center = center }

    private var tint: Color {
        center.contexts.first { $0.id == center.context }?.color(scheme) ?? .accentColor
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                if !center.contexts.isEmpty {
                    Picker("Context", selection: $center.context) {
                        Text("Inbox").tag(String?.none)
                        ForEach(center.contexts) { Text($0.label).tag(String?.some($0.id)) }
                    }
                    .pickerStyle(.segmented)
                }
                Spacer()
                recordButton
                Spacer()
                HStack(spacing: 12) {
                    TextField("Type a note", text: $text, axis: .vertical).lineLimit(1...4).textFieldStyle(.roundedBorder)
                    Button("Send", systemImage: "arrow.up.circle.fill") { sendText() }
                        .labelStyle(.iconOnly).font(.title).disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                HStack(spacing: 24) {
                    PhotosPicker(selection: $picked, matching: .images) { Label("Photo", systemImage: "photo") }
                    #if os(iOS)
                    Button("Camera", systemImage: "camera") { showingCamera = true }
                    #endif
                }
                QueueStatusView(center: center, showingEnrollment: $showingEnrollment)
            }
            .padding()
            .tint(tint)
            .navigationTitle("Capture")
            .toolbar { Button("Device", systemImage: "key") { showingEnrollment = true } }
            .sheet(isPresented: $showingEnrollment) { EnrollmentView(center: center) }
            #if os(iOS)
            .fullScreenCover(isPresented: $showingCamera) {
                CameraPicker { data in
                    showingCamera = false
                    if let data { Task { await sendPhoto(data, fileName: "Photo.jpg") } }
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
                    guard let data = try? await item.loadTransferable(type: Data.self) else { problem = "That photo could not be read."; return }
                    await sendPhoto(data, fileName: "Photo.jpg")
                }
            }
            .onChange(of: CaptureLaunch.shared.recordingRequested, initial: true) { _, requested in
                guard requested else { return }
                CaptureLaunch.shared.recordingRequested = false
                if !recorder.isRecording { toggleRecording() }
            }
        }
    }

    private var recordButton: some View {
        VStack(spacing: 12) {
            Button(action: toggleRecording) {
                Image(systemName: recorder.isRecording ? "stop.fill" : "mic.fill")
                    .font(.system(size: 56)).frame(width: 160, height: 160)
                    .background(recorder.isRecording ? Color.red : tint, in: Circle()).foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(recorder.isRecording ? "Stop and send" : "Record")
            if let startedAt = recorder.startedAt {
                Text(startedAt, style: .timer).monospacedDigit().font(.title3)
                Button("Discard", role: .destructive) { recorder.cancel() }
            } else {
                Text("Tap to record. Stopping sends.").foregroundStyle(.secondary)
            }
        }
    }

    private func toggleRecording() {
        if recorder.isRecording {
            guard let recording = recorder.stop() else { problem = "Nothing was recorded."; return }
            Task {
                // The capture is queued first; the place is looked up after and never delays it.
                let location = await LocationProvider.current()
                await center.capture(.audio(recording.data, fileName: recording.fileName), location: location)
            }
        } else {
            Task {
                do { try await recorder.start() } catch AudioRecorder.Failure.microphoneDenied {
                    problem = "Allow the microphone in Settings to record."
                } catch { problem = "Recording could not start." }
            }
        }
    }

    private func sendText() {
        let note = text.trimmingCharacters(in: .whitespacesAndNewlines)
        text = ""
        Task { await center.capture(.note(note)) }
    }

    /// Photos are sent as JPEG so every agent can read them; whatever was typed rides along as the note.
    private func sendPhoto(_ data: Data, fileName: String) async {
        let note = text.trimmingCharacters(in: .whitespacesAndNewlines)
        text = ""
        await center.capture(.file(PhotoEncoder.jpeg(data) ?? data, fileName: fileName), note: note.isEmpty ? nil : note)
    }
}

/// What is waiting, what was refused, and whether this device can send.
struct QueueStatusView: View {
    @Bindable var center: CaptureCenter
    @Binding var showingEnrollment: Bool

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
            ForEach(center.rejected) { item in
                HStack {
                    Label(item.rejectionMessage, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    Spacer()
                    Button("Remove") { Task { await center.discard(item) } }
                }
            }
        }
        .font(.footnote)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { await center.refresh() }
    }
}

extension QueuedCapture {
    /// The service's own short explanation, for example "Not sent: too large".
    var rejectionMessage: String {
        if case .rejected(let reason, let message) = state { return message ?? "Not sent: \(reason)" }
        return ""
    }
}
