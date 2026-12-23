import HumanwareKit
import SwiftUI

/// Video sessions in Settings: the motion switch, then each session with
/// where it is. A session can be tagged and given a note from its row until
/// the mini confirms it. Retry for a refused one; delete with the warning
/// recordings have for an unsent one.
struct VideoSessionsScreen: View {
    @Bindable var center: VideoSessionCenter
    @State private var deleting: VideoSessionRow?
    @State private var editing: VideoSessionRow?

    var body: some View {
        List {
            Section {
                Toggle("Smooth motion", isOn: Binding(get: { center.smoothMotion }, set: { center.setSmoothMotion($0) }))
            } footer: {
                Text(center.smoothMotion
                     ? "Sessions record at 60 a second. Turn this off for 30 a second if the iPhone runs hot."
                     : "Sessions record at 30 a second. Turn this on for 60, which follows fast movement better.")
            }
            Section {
                ForEach(center.rows) { row in
                    Button { editing = row } label: { VideoSessionRowView(row: row) { center.retry(row.id) } }
                        .buttonStyle(.plain)
                        .swipeActions {
                            if row.state != .recording {
                                Button("Delete", role: .destructive) { if row.isUndelivered { deleting = row } else { center.delete(row.id) } }
                            }
                        }
                }
            } footer: {
                Text("A session stays on this iPhone until the mini confirms every byte, and for 30 days after.")
            }
        }
        .overlay {
            if center.rows.isEmpty {
                Text("Video sessions you record are listed here.").font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
        .navigationTitle("Video sessions")
        // Progress moves while this screen is open.
        .task {
            while !Task.isCancelled {
                await center.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .confirmationDialog("Delete this session?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { row in
            Button("Delete Session", role: .destructive) { center.delete(row.id) }
            Button("Keep", role: .cancel) {}
        } message: { _ in
            Text("It has not reached your mini. Deleting removes the only copy of the video, and it cannot be recovered.")
        }
        .sheet(item: $editing) { row in
            VideoSessionEditor(center: center, id: row.id)
        }
    }
}

private struct VideoSessionRowView: View {
    let row: VideoSessionRow
    let retry: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(row.title).font(.subheadline)
                Text(row.detail).font(.caption).foregroundStyle(.secondary)
                if let progress = row.progress { ProgressView(value: progress).frame(maxWidth: 230) }
                if let note = row.note { Text(note).font(.caption).foregroundStyle(row.isWarning ? .orange : .secondary) }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Text(row.status).font(.caption).multilineTextAlignment(.trailing)
                    .foregroundStyle(row.isWarning ? .orange : .secondary)
                if row.canRetry { Button("Retry", systemImage: "arrow.clockwise", action: retry).labelStyle(.iconOnly).buttonStyle(.borderless) }
            }
        }
        .contentShape(Rectangle())
    }
}

/// A session's label and note, from its row. The manifest waits while this
/// is open, so the words typed here are the ones that are sent.
struct VideoSessionEditor: View {
    let center: VideoSessionCenter
    let id: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                if let record = center.record(id) {
                    Section {
                        LabeledContent("Recorded", value: record.startedDate.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "")
                        LabeledContent("Length", value: VideoRules.durationText(record.recordedSeconds))
                        LabeledContent("Size", value: VideoRules.sizeText(record.totalBytes) + " · " + VideoRules.takesText(record.takes.count))
                    }
                    if record.canEdit {
                        Section { VideoNoteFields(center: center, id: id, canDictate: !center.isRecording) }
                    } else if record.phase == .saved {
                        Section {
                            LabeledContent("Label", value: record.label.map(VideoRules.labelTitle) ?? "None")
                            if let note = record.note, !note.isEmpty { Text(note) }
                        } footer: {
                            Text("This session is with your mini. Add anything more in its thread.")
                        }
                    }
                }
            }
            .navigationTitle("Video session")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        // The manifest waits while this is open, and goes when it closes.
        .task { center.hold(id) }
        .onDisappear { center.release(id) }
    }
}

/// The label chips and the note, typed or dictated. Each change is kept at once.
struct VideoNoteFields: View {
    let center: VideoSessionCenter
    let id: String
    let canDictate: Bool
    @State private var label: String?
    @State private var note = ""
    @State private var loaded = false
    #if os(iOS)
    @State private var dictation = Dictation()
    @State private var canRecognize = false
    /// The note as dictation last wrote it; once the owner edits it by hand, later words no longer replace it.
    @State private var dictated: String?
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("What was it?").font(.footnote).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                ForEach(VideoRules.labels, id: \.self) { name in
                    let chosen = label == name
                    Button(VideoRules.labelTitle(name)) { label = chosen ? nil : name }
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(chosen ? Color.accentColor : Color.secondary.opacity(0.15), in: Capsule())
                        .foregroundStyle(chosen ? Color.white : Color.primary)
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(chosen ? .isSelected : [])
                }
            }
            Text("Note").font(.footnote).foregroundStyle(.secondary)
            #if os(iOS)
            // Typing waits while words are arriving, so neither overwrites the other.
            TextField("Add a note for this session", text: $note, axis: .vertical).lineLimit(3...8).textFieldStyle(.roundedBorder)
                .disabled(dictation.isListening)
            if canRecognize {
                Button(dictation.isListening ? "Stop" : "Dictate", systemImage: dictation.isListening ? "stop.circle.fill" : "mic") {
                    toggleDictation()
                }
                .tint(dictation.isListening ? .red : nil)
                .disabled(!canDictate && !dictation.isListening)
                if let problem = dictation.problem { Text(problem).font(.footnote).foregroundStyle(.orange) }
            }
            #else
            TextField("Add a note for this session", text: $note, axis: .vertical).lineLimit(3...8)
            #endif
        }
        .task {
            if let record = center.record(id) { label = record.label; note = record.note ?? "" }
            loaded = true
            #if os(iOS)
            canRecognize = Dictation.isSupported
            #endif
        }
        .onChange(of: label) { _, new in if loaded { Task { await center.setLabel(id, new) } } }
        .onChange(of: note) { _, new in if loaded { Task { await center.setNote(id, new) } } }
        #if os(iOS)
        .onDisappear { dictation.onText = nil; dictation.stop() }
        #endif
    }

    #if os(iOS)
    /// Spoken words follow whatever the note already says.
    private func toggleDictation() {
        if dictation.isListening { dictation.stop(); return }
        guard canDictate else { return }
        let before = note.trimmingCharacters(in: .whitespacesAndNewlines)
        dictated = note
        dictation.onText = { said in
            // The last words can arrive just after Stop; they do not replace what was typed since.
            guard note == dictated else { return }
            let text = before.isEmpty ? said : before + " " + said
            note = text
            dictated = text
        }
        Task { await dictation.start() }
    }
    #endif
}
