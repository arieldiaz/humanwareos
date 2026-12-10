import Foundation
import UniformTypeIdentifiers

extension SharedItems {
    /// The file types capture intake accepts, in the order a shared item is
    /// asked for them: a photo offered as both HEIC and JPEG is taken as JPEG,
    /// which every agent can read.
    static let fileTypes: [UTType] = [.jpeg, .png, .heic, .gif, .webP, .pdf]

    /// Loads what a share sheet handed over. Each attachment becomes a file, a
    /// link or text; anything else is counted in `skipped`, never dropped silently.
    @MainActor
    public static func load(from providers: [NSItemProvider]) async -> SharedItems {
        var items = SharedItems()
        for (index, provider) in providers.enumerated() {
            if let type = fileTypes.first(where: { provider.hasItemConformingToTypeIdentifier($0.identifier) }) {
                guard let data = await provider.data(for: type), !data.isEmpty else { items.skipped += 1; continue }
                let suggested = ((provider.suggestedName ?? "") as NSString).deletingPathExtension
                let base = suggested.isEmpty ? "Shared-\(index + 1)" : suggested
                items.files.append(SharedFile(data: data, fileName: "\(base).\(type.preferredFilenameExtension ?? "bin")"))
            } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier), let url = await provider.object(URL.self) {
                if url.isFileURL { items.skipped += 1 } else { items.links.append(url) }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier), let text = await provider.object(String.self) {
                items.texts.append(text)
            } else {
                items.skipped += 1
            }
        }
        return items
    }
}

private extension NSItemProvider {
    @MainActor
    func data(for type: UTType) async -> Data? {
        await withCheckedContinuation { continuation in
            _ = loadDataRepresentation(for: type) { data, _ in continuation.resume(returning: data) }
        }
    }

    @MainActor
    func object<Value>(_ kind: Value.Type) async -> Value? where Value: _ObjectiveCBridgeable & Sendable, Value._ObjectiveCType: NSItemProviderReading {
        await withCheckedContinuation { continuation in
            _ = loadObject(ofClass: kind) { value, _ in continuation.resume(returning: value) }
        }
    }
}
