import Foundation

/// The `multipart/form-data` body for one capture attempt. Only the boundary
/// differs between attempts; every field comes from the frozen record.
public struct CaptureForm: Sendable {
    public let boundary: String
    public var contentType: String { "multipart/form-data; boundary=\(boundary)" }
    /// Everything before the file's bytes, and everything after them.
    let head: Data
    let tail: Data

    public init(_ item: QueuedCapture, boundary: String = "HumanwareKit-\(UUID().uuidString)") {
        self.boundary = boundary
        var fields: [(String, String?)] = [
            ("deviceName", item.device.name),
            ("deviceModel", item.device.model),
            ("capturedAt", item.capturedAt),
            ("client", item.client),
            ("context", item.context),
        ]
        if let location = item.location {
            fields += [
                ("latitude", String(location.latitude)),
                ("longitude", String(location.longitude)),
                ("locationCity", location.city),
                ("locationState", location.state),
                ("locationName", location.name),
            ]
        }
        var filePart: (name: String, fileName: String)?
        switch item.payload {
        case .audio(let fileName): filePart = ("audio", fileName)
        case .file(let fileName): filePart = ("file", fileName)
        case .dictation(let text): fields.append(("text", text))
        case .link(let url): fields.append(("url", url.absoluteString))
        case .note(let text): fields.append(("note", text))
        }
        if item.kind == .file || item.kind == .link {
            fields.append(("note", item.note))
        }

        var head = Data(), tail = Data()
        func line(_ string: String, _ data: inout Data) { data.append(Data((string + "\r\n").utf8)) }
        for case let (name, value?) in fields {
            line("--\(boundary)", &head)
            line("Content-Disposition: form-data; name=\"\(name)\"", &head)
            line("", &head)
            line(value, &head)
        }
        if let filePart {
            line("--\(boundary)", &head)
            line("Content-Disposition: form-data; name=\"\(filePart.name)\"; filename=\"\(Self.quoted(filePart.fileName))\"", &head)
            line("Content-Type: \(Self.mimeType(forFileName: filePart.fileName))", &head)
            line("", &head)
            line("", &tail)
        }
        line("--\(boundary)--", &tail)
        self.head = head
        self.tail = tail
    }

    /// Writes the body to `url`, copying the payload in 1 MiB pieces.
    public func write(payloadFile: URL?, to url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: head, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        try output.seekToEnd()
        if let payloadFile {
            let input = try FileHandle(forReadingFrom: payloadFile)
            defer { try? input.close() }
            while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
                try output.write(contentsOf: chunk)
            }
        }
        try output.write(contentsOf: tail)
    }

    /// Escapes a value for a quoted header parameter: backslash and quote are
    /// escaped, CR and LF removed so a file name cannot inject headers.
    static func quoted(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
    }

    /// A best guess from the extension; the service sniffs the bytes anyway.
    static func mimeType(forFileName name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "m4a": "audio/mp4"
        case "wav": "audio/wav"
        case "caf": "audio/x-caf"
        case "mp3": "audio/mpeg"
        case "jpg", "jpeg": "image/jpeg"
        case "png": "image/png"
        case "heic": "image/heic"
        case "gif": "image/gif"
        case "webp": "image/webp"
        case "pdf": "application/pdf"
        case "json": "application/json"
        default: "application/octet-stream"
        }
    }
}
