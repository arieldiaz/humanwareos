#if os(iOS)
import Foundation
import HumanwareKit
import HumanwareShared
import WatchConnectivity

/// Receives recordings from the Watch app over WatchConnectivity and hands
/// them to the `WatchInbox`, which adopts them into the capture queue with the
/// Watch's identity and acknowledges on the durable `transferUserInfo`
/// channel. Activated at launch, before any screen, so a transfer delivered
/// while the app starts is not missed.
///
/// Compiled for the iPhone SDK; WatchConnectivity file transfer needs a paired
/// Watch and phone and has never run.
public final class WatchReceiver: NSObject, WCSessionDelegate, Sendable {
    public let inbox: WatchInbox

    public init(environment: CaptureEnvironment) {
        inbox = WatchInbox(directory: environment.container.appendingPathComponent("watch-inbox", isDirectory: true),
                           queue: environment.queue, link: ReceiptLink())
    }

    public func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// The system deletes the file when this returns, so it is staged here,
    /// synchronously; verification, adoption and the acknowledgement follow.
    public func session(_ session: WCSession, didReceive file: WCSessionFile) {
        guard let transfer = WatchTransfer(metadata: file.metadata) else { return }
        do {
            try WatchInbox.stage(file.fileURL, transfer: transfer, in: inbox.directory)
        } catch {
            return // Not acknowledged: the Watch keeps the original and sends it again.
        }
        let inbox = inbox
        Task {
            await inbox.process()
            NotificationCenter.default.post(name: .watchRecordingArrived, object: nil)
        }
    }

    public func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: (any Error)?) {
        guard activationState == .activated else { return }
        let inbox = inbox
        Task {
            await inbox.process()
            await inbox.reportDeliveries()
        }
    }

    public func sessionDidBecomeInactive(_ session: WCSession) {}

    /// The owner switched to another Watch: activate again for the new one.
    public func sessionDidDeactivate(_ session: WCSession) { session.activate() }
}

/// Acknowledgements and delivery reports, queued by the system until the Watch app runs.
struct ReceiptLink: WatchReceiptLink {
    func send(_ receipt: WatchReceipt) async -> Bool {
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else { return false }
        session.transferUserInfo(receipt.userInfo)
        return true
    }
}
#endif
