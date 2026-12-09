import HumanwareShared
import SwiftUI

/// A photo on its way out: the bytes that will be sent, when it was taken,
/// what it is for, and the owner's note.
struct PhotoDraft: Identifiable {
    let id = UUID()
    /// JPEG, already sized for sending.
    let data: Data
    var takenAt: Date
    var mark: CaptureMark?
    var note: String
}

/// The camera, opened for a plain photo or for a meal.
struct CameraRequest: Identifiable {
    let id = UUID()
    let mark: CaptureMark?
}

/// The step between choosing a photo and sending it: what it is for, when it
/// was taken, and a note, typed or spoken. One capture leaves, the photo with
/// its note, marked and timed as shown here.
struct PhotoComposer: View {
    @State private var draft: PhotoDraft
    @State private var preview: Image?
    #if os(iOS)
    @State private var dictation = Dictation()
    @State private var canRecognize = false
    /// The note as dictation last wrote it; once the owner edits it by hand, later words no longer replace it.
    @State private var dictated: String?
    @Environment(\.scenePhase) private var phase
    #endif
    /// Where an unmarked photo goes, such as "your inbox".
    let destination: String
    /// False while the app is recording a voice note, which holds the microphone.
    let canDictate: Bool
    /// Called once with the draft as edited, and whether to send it.
    let done: (PhotoDraft, Bool) -> Void

    init(draft: PhotoDraft, destination: String, canDictate: Bool, done: @escaping (PhotoDraft, Bool) -> Void) {
        _draft = State(initialValue: draft)
        self.destination = destination
        self.canDictate = canDictate
        self.done = done
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    (preview ?? Image(systemName: "photo")).resizable().scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: 240)
                        .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                        .accessibilityLabel("The photo")
                }
                Section {
                    Picker("For", selection: $draft.mark) {
                        ForEach(CaptureMark.allCases) { Text($0.label).tag(CaptureMark?.some($0)) }
                        Text("Other").tag(CaptureMark?.none)
                    }
                    .pickerStyle(.segmented)
                    DatePicker("Taken", selection: $draft.takenAt, in: ...Date())
                } footer: {
                    Text(draft.mark?.explanation ?? "Sent to \(destination).")
                }
                Section("Note") {
                    #if os(iOS)
                    // Typing waits while words are arriving, so neither overwrites the other.
                    TextField("Add a note", text: $draft.note, axis: .vertical).lineLimit(2...8).disabled(dictation.isListening)
                    if canRecognize {
                        Button(dictation.isListening ? "Stop" : "Dictate", systemImage: dictation.isListening ? "stop.circle.fill" : "mic") {
                            toggleDictation()
                        }
                        .tint(dictation.isListening ? .red : nil)
                        .disabled(!canDictate && !dictation.isListening)
                        if let problem = dictation.problem { Text(problem).font(.footnote).foregroundStyle(.orange) }
                    }
                    #else
                    TextField("Add a note", text: $draft.note, axis: .vertical).lineLimit(2...8)
                    #endif
                }
            }
            .navigationTitle(draft.mark?.label ?? "Photo")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { finish(send: false) } }
                ToolbarItem(placement: .confirmationAction) { Button("Send") { finish(send: true) } }
            }
        }
        // Leaving is Cancel or Send: a swipe would drop a photo that exists nowhere else.
        .interactiveDismissDisabled()
        .task {
            preview = Self.image(draft.data)
            #if os(iOS)
            canRecognize = Dictation.isSupported
            #endif
        }
        #if os(iOS)
        .onDisappear { dictation.stop() }
        // The app holds the microphone in the background for voice notes only.
        .onChange(of: phase) { _, phase in if phase == .background { dictation.stop() } }
        // A voice note started from outside the app (the Action button) takes the microphone.
        .onChange(of: canDictate) { _, free in if !free { dictation.stop(releasingAudio: false) } }
        #endif
    }

    private func finish(send: Bool) {
        #if os(iOS)
        // Words still being recognized after this are dropped; what is on screen is what is sent.
        dictation.onText = nil
        dictation.stop()
        #endif
        done(draft, send)
    }

    #if os(iOS)
    /// Spoken words follow whatever the note already says.
    private func toggleDictation() {
        if dictation.isListening { dictation.stop(); return }
        guard canDictate else { return }
        let before = draft.note.trimmingCharacters(in: .whitespacesAndNewlines)
        dictated = draft.note
        dictation.onText = { said in
            // The last words can arrive just after Stop; they do not replace what was typed since.
            guard draft.note == dictated else { return }
            let note = before.isEmpty ? said : before + " " + said
            draft.note = note
            dictated = note
        }
        Task { await dictation.start() }
    }
    #endif

    private static func image(_ data: Data) -> Image? {
        #if canImport(UIKit)
        UIImage(data: data).map(Image.init(uiImage:))
        #elseif canImport(AppKit)
        NSImage(data: data).map(Image.init(nsImage:))
        #else
        nil
        #endif
    }
}
