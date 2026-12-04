import Foundation
import HumanwareKit
import WatchConnectivity

/// WatchConnectivity on the Watch: background file transfers to the phone,
/// and the phone's receipts, which arrive on the durable `transferUserInfo`
/// channel. Events go to the capture center as a stream.
///
/// Compiled against the watchOS SDK only. File transfer is not supported in
/// the simulator and has never run on a paired Watch and phone.
final class WatchSessionLink: NSObject, WCSessionDelegate, WatchFileLink, Sendable {
    enum Event: Sendable {
        case receipt(WatchReceipt)
        /// The session activated or the phone became reachable: time to send what is unacknowledged.
        case connected
    }

    let events: AsyncStream<Event>
    private let continuation: AsyncStream<Event>.Continuation

    override init() {
        (events, continuation) = AsyncStream.makeStream(of: Event.self)
        super.init()
    }

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    // MARK: WatchFileLink

    func transfer(_ file: URL, _ transfer: WatchTransfer) async -> Bool {
        let session = WCSession.default
        guard session.activationState == .activated else { return false }
        session.transferFile(file, metadata: transfer.metadata)
        return true
    }

    func outstanding() async -> Set<String> {
        Set(WCSession.default.outstandingFileTransfers.compactMap { WatchTransfer(metadata: $0.file.metadata)?.identity.sequenceKey })
    }

    // MARK: WCSessionDelegate

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: (any Error)?) {
        if activationState == .activated { continuation.yield(.connected) }
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        if let receipt = WatchReceipt(userInfo: userInfo) { continuation.yield(.receipt(receipt)) }
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        if session.isReachable { continuation.yield(.connected) }
    }

    func sessionCompanionAppInstalledDidChange(_ session: WCSession) {
        if session.isCompanionAppInstalled { continuation.yield(.connected) }
    }
}
