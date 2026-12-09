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
    @State private var canRecognize = Dictation.isSupported
    #endif
    /// Where an unmarked photo goes, such as "your inbox".
    let destination: String
    /// False while the app is recording a voice note, which holds the microphone.
    let canDictate: Bool
    /// Called once with the draft as edited, and whether to send it.
    let done: (PhotoDraft, Bool) -> Void

    init(draft: PhotoDraft, destination: String, canDictate: Bool, done: @escaping (PhotoDraft, Bool) -> Void) {
        _draft = State(initialValue: draft)
        _preview = State(initialValue: Self.image(draft.data))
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
                    TextField("Add a note", text: $draft.note, axis: .vertical).lineLimit(2...8)
                    #if os(iOS)
                    if canRecognize {
                        Button(dictation.isListening ? "Stop" : "Dictate", systemImage: dictation.isListening ? "stop.circle.fill" : "mic") {
                            toggleDictation()
                        }
                        .tint(dictation.isListening ? .red : nil)
                        .disabled(!canDictate)
                        if let problem = dictation.problem { Text(problem).font(.footnote).foregroundStyle(.orange) }
                    }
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
        #if os(iOS)
        .onDisappear { dictation.stop() }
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
        let before = draft.note.trimmingCharacters(in: .whitespacesAndNewlines)
        dictation.onText = { said in draft.note = before.isEmpty ? said : before + " " + said }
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
