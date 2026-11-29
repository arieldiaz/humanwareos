import Foundation
import HumanwareKit

/// The one place the app and its extensions build their shared pieces, so all
/// of them queue into the same directory and read the same credential.
public struct CaptureEnvironment: Sendable {
    public let configuration: AppConfiguration
    public let credentials: any CredentialStore
    public let queue: CaptureQueue
    /// App Group container: the capture queue and the last thread snapshot live here.
    public let container: URL

    public enum Failure: Error, Sendable { case noSharedContainer(String) }

    public init(configuration: AppConfiguration, device: CaptureDevice, credentials: (any CredentialStore)? = nil,
                container: URL? = nil, transport: any CaptureTransport = URLSessionTransport()) throws {
        guard let container = container
            ?? FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: configuration.appGroup)
        else { throw Failure.noSharedContainer(configuration.appGroup) }
        let store = credentials ?? KeychainCredentialStore(accessGroup: configuration.keychainGroup)
        let client = CaptureClient(endpoint: configuration.captureURL, credentials: StoredCredentials(store: store), transport: transport)
        self.configuration = configuration
        self.credentials = store
        self.container = container
        self.queue = CaptureQueue(directory: container.appendingPathComponent("capture-queue", isDirectory: true),
                                  client: client, device: device, clientLabel: configuration.clientLabel)
    }

    public var threadCache: URL { container.appendingPathComponent("threads.json") }
}
