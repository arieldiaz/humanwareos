import Foundation

/// The app and keyboard have their own App Group, without the capture queue or Keychain.
/// The extension owns the request, the app owns the result. A UUID binds a single turn.
public struct KeyboardBridge: Sendable {
    public enum Action: String, Codable, Sendable { case photo, meal, voice, dictate }
    public struct Request: Codable, Sendable {
        public let id: UUID
        public let action: Action
        public let date: Date
        public init(_ action: Action, date: Date = Date()) {
            self.id = UUID()
            self.action = action
            self.date = date
        }
        public func fresh(at now: Date) -> Bool {
            (0..<45).contains(now.timeIntervalSince(date))
        }
    }
    public enum Status: Codable, Equatable, Sendable {
        case listening, processing, text(String), failed(String)
    }
    public struct Note: Codable, Sendable {
        public let text: String
        public let date: Date
    }
    public let folder: URL
    public init(folder: URL) { self.folder = folder }

    #if os(iOS)
    public static var current: Self? {
        guard let name = Bundle.main.object(forInfoDictionaryKey: "KeyboardGroup") as? String,
              let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: name)
        else { return nil }
        return Self(folder: root)
    }
    #endif

    private func write<T: Encodable>(_ item: T, to url: URL) throws {
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtection)
        #endif
        try JSONEncoder().encode(item).write(to: url, options: options)
    }
    private func read<T: Decodable>(_ type: T.Type, _ url: URL) throws -> T? {
        do { return try JSONDecoder().decode(type, from: Data(contentsOf: url)) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }
    private var requestURL: URL { folder.appendingPathComponent("request") }
    public func request() throws -> Request? { try read(Request.self, requestURL) }
    public func begin(_ request: Request) throws {
        try cleanExpired()
        try write(request, to: requestURL)
    }

    public func cleanExpired(now: Date = Date()) throws {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])
        for file in files where ["stop", "result"].contains(file.pathExtension) {
            let date = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if let date, now.timeIntervalSince(date) > 120 { try FileManager.default.removeItem(at: file) }
        }
    }

    public func available(at now: Date = Date()) throws -> Request? {
        guard let item = try request(), item.fresh(at: now), try cancelled(item.id) == nil,
              try result(item.id) == nil else { return nil }
        return item
    }
    private func file(_ id: UUID, _ kind: String) -> URL {
        folder.appendingPathComponent(id.uuidString + "." + kind)
    }
    public func signal(_ id: UUID, cancel: Bool) throws {
        try write(cancel, to: file(id, "stop"))
    }
    public func cancelled(_ id: UUID) throws -> Bool? {
        try read(Bool.self, file(id, "stop"))
    }
    public func report(_ status: Status, for id: UUID) throws {
        try write(status, to: file(id, "result"))
    }
    public func result(_ id: UUID) throws -> Status? {
        try read(Status.self, file(id, "result"))
    }
    public func clear(_ id: UUID) throws {
        try signal(id, cancel: true)
        do { try FileManager.default.removeItem(at: file(id, "result")) }
        catch CocoaError.fileNoSuchFile { return }
    }
    public func saveNote(_ text: String) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CocoaError(.fileWriteInvalidFileName) }
        try write(Note(text: trimmed, date: Date()), to: file(UUID(), "note"))
    }
    public func pendingNotes() throws -> [(URL, Note)] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "note" }
            .compactMap { url in try read(Note.self, url).map { (url, $0) } }
            .sorted { $0.1.date < $1.1.date }
    }
}
