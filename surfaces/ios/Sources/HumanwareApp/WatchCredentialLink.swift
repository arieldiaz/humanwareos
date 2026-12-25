#if os(iOS)
import Foundation
import HumanwareKit
import Synchronization
import WatchConnectivity

/// Gives the paired Watch this iPhone's device credential, so the Watch sends
/// its own recordings. It travels on WatchConnectivity's application
/// context, which the system delivers once the Watch app runs and which holds
/// only the latest value: the credential, or none once this iPhone is
/// unenrolled, which removes it from the Watch. Sent when the session
/// activates, when the Watch app is installed or the paired Watch changes,
/// and after enrolling or unenrolling. Activated at launch, before any screen.
///
/// It also relays today's protein to the Watch's Protein complication, which
/// cannot reach the dashboard feed: whenever the app's own read of the feed
/// succeeds (`relay`), as a complication user info while the system's daily
/// allowance of them lasts (it is 0 when no complication is on the active
/// face) and as an ordinary user info after that. A reading the Watch already
/// has is not sent again.
///
/// Compiled for the iPhone SDK; it needs a paired Watch and has never run.
final class WatchCredentialLink: NSObject, WCSessionDelegate, Sendable {
    private let credentials: any CredentialStore
    private let relayed = Mutex(Relay())

    /// The latest reading the feed gave, and the one last handed to the system.
    private struct Relay {
        var latest: WatchTodayUpdate?
        var sent: WatchTodayUpdate?
    }

    init(credentials: any CredentialStore) {
        self.credentials = credentials
    }

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// Sends the credential this iPhone holds now, unless the Watch already
    /// has it. Nothing is sent while the Keychain cannot be read (before the
    /// first unlock); the next activation tries again.
    ///
    /// `again` sends it even so: a Watch app installed afresh holds no
    /// context, while this side still remembers the one it sent, and the
    /// system does not promise to deliver a context equal to the last. The
    /// added time makes it a new one; the Watch reads only the credential.
    func sync(again: Bool = false) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled,
              let update = try? WatchCredentialUpdate(current: credentials),
              again || WatchCredentialUpdate(applicationContext: session.applicationContext) != update else { return }
        var context = update.applicationContext
        if again { context["humanware.sentAt"] = Date() }
        try? session.updateApplicationContext(context)
    }

    /// The app read the feed: sends the Watch today's protein if it is a
    /// reading the Watch does not have. One read before the session is active
    /// or the Watch app is installed waits for that and goes then.
    func relay(_ snapshot: DashboardSnapshot) {
        guard let update = WatchTodayUpdate(snapshot: snapshot) else { return }
        relayed.withLock { $0.latest = update }
        sendToday()
    }

    private func sendToday() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else { return }
        let update = relayed.withLock { state -> WatchTodayUpdate? in
            guard let latest = state.latest, state.sent.map({ !latest.isSameReading(as: $0) }) ?? true else { return nil }
            state.sent = latest
            return latest
        }
        guard let update else { return }
        if session.remainingComplicationUserInfoTransfers > 0 {
            session.transferCurrentComplicationUserInfo(update.userInfo)
        } else {
            session.transferUserInfo(update.userInfo)
        }
    }

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: (any Error)?) {
        sync()
        sendToday()
    }

    /// The Watch app was installed, or the owner paired another Watch: it has no reading yet.
    func sessionWatchStateDidChange(_ session: WCSession) {
        sync(again: true)
        relayed.withLock { $0.sent = nil }
        sendToday()
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}

    /// The owner switched to another Watch: activate again for the new one.
    func sessionDidDeactivate(_ session: WCSession) { session.activate() }
}
#endif
