import HumanwareKit
import SwiftUI

/// The one screen: a large record/stop button with the elapsed time, what
/// stops sending if anything does, and the recordings on this Watch with
/// where each one is, in the iPhone's words.
struct WatchCaptureView: View {
    @Bindable var center: WatchCaptureCenter
    @State private var player = WatchPlayer()

    private var recorder: VoiceRecorder { center.recorder }

    var body: some View {
        List {
            Section {
                VStack(spacing: 6) {
                    Button {
                        player.stop()
                        Task { await center.toggle() }
                    } label: {
                        Image(systemName: recorder.isRecording ? "stop.fill" : "mic.fill")
                            .font(.system(size: 34))
                            .frame(width: 88, height: 88)
                            .background(recorder.isRecording ? Color.red : Color.accentColor, in: Circle())
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(recorder.isRecording ? "Stop and save" : "Record")
                    if let startedAt = recorder.startedAt {
                        // From when the microphone started, so it is right after the screen was off.
                        Text(startedAt, style: .timer).monospacedDigit().font(.title3)
                    } else {
                        Text("Stop saves it on this Watch.").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
            }
            if let notice = center.notice {
                Section {
                    Text(notice).font(.footnote).foregroundStyle(.orange)
                }
            }
            if !center.rows.isEmpty {
                Section("Recordings") {
                    ForEach(center.rows) { row in
                        Button {
                            if let audio = row.audio, !recorder.isRecording { player.toggle(audio) }
                        } label: {
                            RecordingRowView(row: row, playing: row.audio != nil && player.playing == row.audio)
                        }
                    }
                }
            }
        }
        .alert("Recording", isPresented: Binding(get: { center.problem != nil }, set: { if !$0 { center.problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(center.problem ?? "") }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                player.update()
            }
        }
    }
}

struct RecordingRowView: View {
    let row: RecordingRow
    let playing: Bool

    private var capturedAt: Date? {
        try? Date(row.capturedAt, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    private var color: Color {
        switch row.state {
        case .sent: .green
        case .problem, .refused: .orange
        case .saved, .waiting: .secondary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                if let date = capturedAt { Text(date, format: .dateTime.month(.abbreviated).day().hour().minute()) }
                Spacer()
                if playing { Image(systemName: "speaker.wave.2.fill") }
            }
            .font(.footnote)
            if let duration = row.duration {
                Text(Duration.seconds(duration), format: .time(pattern: .minuteSecond)).monospacedDigit()
            }
            if let microphone = row.microphone { Text(microphone).font(.caption2).foregroundStyle(.secondary) }
            Text(row.state.label).font(.caption2).foregroundStyle(color)
            if let interruption = row.interruption { Text("Interrupted: \(interruption)").font(.caption2).foregroundStyle(.orange) }
        }
    }
}
