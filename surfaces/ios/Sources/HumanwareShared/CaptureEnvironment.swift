import Foundation
import HumanwareKit

/// The one place the app and its extensions build their shared pieces, so all
/// of them queue into the same directory and read the same credential.
public struct CaptureEnvironment: Sendable {
    public let configuration: AppConfiguration
    public let credentials: any CredentialStore
    public let device: CaptureDevice
    public let queue: CaptureQueue
    /// Recordings from the moment they start until the queue adopts them.
    public let recordings: RecordingStore
    /// App Group container: recordings, the capture queue and the last thread snapshot live here.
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
        self.device = device
        self.container = container
        self.queue = CaptureQueue(directory: container.appendingPathComponent("capture-queue", isDirectory: true),
                                  client: client, device: device, clientLabel: configuration.clientLabel)
        self.recordings = RecordingStore(directory: container.appendingPathComponent("recordings", isDirectory: true))
    }

    public var threadCache: URL { container.appendingPathComponent("threads.json") }

    /// A new recording's identity: this device, this build, now, and the chosen context.
    public func newRecording(context: String?) -> CaptureIdentity {
        CaptureIdentity(capturedAt: Date(), device: device, client: configuration.clientLabel, context: context)
    }

    /// Recovers and hands over every finished recording, then returns what is still here.
    @discardableResult
    public func reconcileRecordings() async -> [RecordingManifest] {
        await recordings.reconcile(into: queue, device: device, client: configuration.clientLabel)
    }
}
