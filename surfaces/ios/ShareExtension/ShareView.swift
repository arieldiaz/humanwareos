import HumanwareKit
import HumanwareShared
import SwiftUI

/// The share sheet: what is being sent, an optional note, the context switch,
/// and Send. Everything is queued durably first, then handed to the
/// extension's own background upload session, which finishes after the sheet
/// closes; if the extension is gone by then, iOS hands the result to the app.
struct ShareView: View {
    enum Phase: Equatable { case loading, ready, sending, finished(String), failed(String) }

    let providers: [NSItemProvider]
    let environment: CaptureEnvironment?
    let done: () -> Void
    @State private var items = SharedItems()
    @State private var note = ""
    @State private var context: String?
    @State private var phase = Phase.loading

    var body: some View {
        NavigationStack {
            Form {
                switch phase {
                case .loading: ProgressView()
                case .failed(let message), .finished(let message): Text(message)
                case .ready, .sending:
                    Section { Text(summary) }
                    if let contexts = environment?.configuration.contexts, !contexts.isEmpty {
                        Picker("Context", selection: $context) {
                            Text("Inbox").tag(String?.none)
                            ForEach(contexts) { Text($0.label).tag(String?.some($0.id)) }
                        }
                        .pickerStyle(.segmented)
                    }
                    TextField("Add a note", text: $note, axis: .vertical).lineLimit(2...6)
                }
            }
            .navigationTitle("Send to inbox")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(isOver ? "Done" : "Cancel", action: done) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") { Task { await send() } }.disabled(phase != .ready || !canSend)
                }
            }
            .task {
                guard environment != nil else { phase = .failed("This build is not configured. Open the app for details."); return }
                items = await SharedItems.load(from: providers)
                phase = .ready
            }
        }
    }

    private var isOver: Bool {
        switch phase {
        case .finished, .failed: true
        default: false
        }
    }

    private var canSend: Bool { !items.isEmpty || !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var summary: String {
        var parts: [String] = []
        if !items.files.isEmpty { parts.append(items.files.count == 1 ? items.files[0].fileName : "\(items.files.count) files") }
        if !items.links.isEmpty { parts.append(items.links.count == 1 ? (items.links[0].host() ?? "1 link") : "\(items.links.count) links") }
        if parts.isEmpty, let text = items.texts.first { parts.append(String(text.prefix(120))) }
        if items.skipped > 0 { parts.append("\(items.skipped) not sent: only photos, PDFs, links and text can be captured") }
        return parts.isEmpty ? "Nothing here can be captured." : parts.joined(separator: " · ")
    }

    private func send() async {
        guard let environment else { return }
        phase = .sending
        let drafts = items.drafts(note: note, context: context)
        do {
            for draft in drafts { try await environment.queue.enqueue(draft) }
        } catch {
            phase = .failed("Not saved: \(error.localizedDescription)")
            return
        }
        // Saved. The system carries the upload from here.
        let result = await ShareUploads.delivery(environment).send(now: true)
        if result.unauthorized {
            phase = .finished("Saved. This device is not enrolled yet: open the app and scan its code, and this will send.")
        } else if result.uploading > 0 || result.pending == 0 {
            done()
        } else {
            phase = .finished("Saved. It sends when the connection returns.")
        }
    }
}

/// The extension's one background session, created once per extension process.
@MainActor
enum ShareUploads {
    private static var current: CaptureDelivery?

    static func delivery(_ environment: CaptureEnvironment) -> CaptureDelivery {
        if let current { return current }
        let delivery = environment.delivery(.share).1
        current = delivery
        return delivery
    }
}
