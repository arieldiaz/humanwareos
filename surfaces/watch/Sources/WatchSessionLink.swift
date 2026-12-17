import Foundation
import HumanwareKit
import Synchronization
import WatchConnectivity

/// WatchConnectivity on the Watch: it receives the iPhone's credential on the
/// application context (`WatchCredentialUpdate`) and hands each one to the
/// capture center as a stream. At activation it also applies the latest
/// context the system already holds, so an update that arrived while the app
/// could not store it is applied at the next launch.
///
/// Compiled against the watchOS SDK only; it needs a paired iPhone and has never run.
final class WatchSessionLink: NSObject, WCSessionDelegate, Sendable {
    let updates: AsyncStream<WatchCredentialUpdate>
    private let continuation: AsyncStream<WatchCredentialUpdate>.Continuation
    private let count = Mutex(0)

    /// Updates delivered to the stream so far.
    var received: Int { count.withLock { $0 } }

    /// Activated, with nothing more waiting for this app.
    var isSettled: Bool {
        WCSession.default.activationState == .activated && !WCSession.default.hasContentPending
    }

    override init() {
        (updates, continuation) = AsyncStream.makeStream(of: WatchCredentialUpdate.self)
        super.init()
    }

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    private func yield(_ context: [String: Any]) {
        guard let update = WatchCredentialUpdate(applicationContext: context) else { return }
        count.withLock { $0 += 1 }
        continuation.yield(update)
    }

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: (any Error)?) {
        guard activationState == .activated else { return }
        // Recordings an earlier build queued for the phone: they now go to the service from here.
        session.outstandingFileTransfers.forEach { $0.cancel() }
        yield(session.receivedApplicationContext)
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        yield(applicationContext)
    }
}
