import Foundation
import HumanwareKit

/// What a share sheet handed over, already loaded from its item providers.
public struct SharedItems: Sendable, Equatable {
    public var links: [URL] = []
    public var texts: [String] = []
    /// Photos and PDFs, with a file name for each.
    public var files: [SharedFile] = []
    /// Shared things capture intake does not take (a video, say), counted so the sheet can say so.
    public var skipped = 0

    public init(links: [URL] = [], texts: [String] = [], files: [SharedFile] = [], skipped: Int = 0) {
        self.links = links
        self.texts = texts
        self.files = files
        self.skipped = skipped
    }

    /// True when there is nothing to send.
    public var isEmpty: Bool { links.isEmpty && texts.isEmpty && files.isEmpty }
}

public struct SharedFile: Sendable, Equatable {
    public let data: Data
    public let fileName: String

    public init(data: Data, fileName: String) {
        self.data = data
        self.fileName = fileName
    }
}

extension SharedItems {
    /// One capture per shared file or web link, each carrying the owner's note;
    /// shared text travels with them as part of that note, or alone as a typed
    /// note. Captures are spaced a millisecond apart so they keep the order
    /// shown in the share sheet and never collide on capture time.
    ///
    /// A mark takes the place of the context, as it does in the app, and a
    /// marked photo is timed by when it was taken, so a meal shared in the
    /// evening is logged when it was eaten. Unmarked, everything is timed now.
    public func drafts(note: String?, context: String?, mark: CaptureMark? = nil, capturedAt: Date = Date()) -> [CaptureDraft] {
        let webLinks = links.filter { ["http", "https"].contains($0.scheme?.lowercased() ?? "") }
        let typed = note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let shared = texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let words = ([typed] + shared).filter { !$0.isEmpty }.joined(separator: "\n\n")
        var contents: [CaptureDraft.Content] = files.map { .file($0.data, fileName: $0.fileName) } + webLinks.map { .link($0) }
        let items = !contents.isEmpty
        if !items, !words.isEmpty { contents = [.note(words)] }
        let taken = mark == nil ? [] : takenTimes(now: capturedAt)
        return contents.enumerated().map { index, content in
            let at = (index < taken.count ? taken[index] : nil) ?? capturedAt
            return CaptureDraft(content, note: items && !words.isEmpty ? words : nil, context: mark?.rawValue ?? context,
                                capturedAt: at.addingTimeInterval(Double(index) / 1000))
        }
    }

    /// When each shared file was taken, in the files' order: nil for a PDF, a
    /// screenshot, or any photo that carries no date.
    public func takenTimes(now: Date = Date()) -> [Date?] {
        files.map { PhotoTimestamp.takenAt($0.data, now: now) }
    }
}
