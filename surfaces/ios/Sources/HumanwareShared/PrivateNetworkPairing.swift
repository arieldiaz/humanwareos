import Foundation
import HumanwareKit

/// What the owner is asked before this phone pairs: the private host the link
/// names and the host this phone's video will be sent to, both as written in
/// the link and never decoded. Anyone can make a pairing link, so nothing is
/// sent until the owner says yes to this.
public struct PairingProposal: Equatable, Sendable {
    let link: PairingLink
    public var privateHost: String { link.origin }
    public var sendsTo: String { link.captureHost }

    public var title: String { "Pair this phone with \(privateHost)?" }
    public var message: String {
        "Video from this phone will be sent to \(sendsTo). Pair only if you just chose Add a phone or tablet on your own Devices page."
    }
}

/// What the Private network row and its page show for this phone's pairing.
public enum PrivateNetworkState: Equatable, Sendable {
    case notPaired
    case paired(name: String, host: String)

    public init(_ paired: PairedDevice?) {
        self = paired.map { .paired(name: $0.name, host: $0.pairedWith) } ?? .notPaired
    }

    /// The row's one line.
    public var summary: String {
        switch self {
        case .notPaired: "Not paired"
        case .paired(let name, _): name
        }
    }

    /// Under the row's line: the host a pairing was made with, or what pairing does.
    public var detail: String {
        switch self {
        case .notPaired: "Pair this phone so it can send video to your private network."
        case .paired(_, let host): "Paired with \(host)"
        }
    }

    public static let forgetNote = "This removes the pairing from this phone only. To stop it for good, revoke this phone on the Devices page of your private network."
}

/// Pairs this phone with the private network from the code the Devices page
/// shows, and keeps the pairing. It only stores and shows it: nothing here
/// sends a capture, and captures keep going where they went before.
public struct PrivateNetworkPairing: Sendable {
    /// The scheme of the link the Devices page draws for this app. The app
    /// registers none: it only reads the link from its own scanner or a paste.
    /// The page's side is `PHONE_SCHEME` in `services/voice-intake/devices/view.js`.
    public static let scheme = "humanwareos-ios"

    /// Reasons this phone refuses or fails to pair, beyond the kit's own.
    public enum Problem: Error, Equatable, Sendable {
        /// Not a link for this app.
        case wrongScheme
        /// The link names a private host other than this build's.
        case wrongHost(String)
        /// The service paired this phone but it could not keep the pairing.
        case notSaved
    }

    let privateHost: String
    let device: CaptureDevice
    /// Where the pairing is kept. Video sessions read the same store when they send.
    public let store: any PairingStore
    let transport: PairingTransport
    let makeKey: @Sendable () throws -> DeviceKey

    public init(configuration: AppConfiguration, device: CaptureDevice, store: any PairingStore,
                transport: @escaping PairingTransport = Pairing.urlSession,
                makeKey: @escaping @Sendable () throws -> DeviceKey = { try DeviceKey.generate() }) {
        privateHost = configuration.privateOrigin.host() ?? ""
        self.device = device
        self.store = store
        self.transport = transport
        self.makeKey = makeKey
    }

    /// The pairing this phone holds, if any. One that cannot be read counts as none.
    public func current() -> PairedDevice? { try? store.load() }

    /// Reads a scanned or pasted link and checks that it names this build's private host.
    public func proposal(for text: String) throws -> PairingProposal {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)) else { throw PairingLink.Failure.unreadable }
        let link = try PairingLink.parse(url)
        guard url.scheme?.lowercased() == Self.scheme else { throw Problem.wrongScheme }
        guard link.origin.lowercased() == privateHost.lowercased() else { throw Problem.wrongHost(link.origin) }
        return PairingProposal(link: link)
    }

    /// Makes this phone's own key, registers it under the proposal's one-time
    /// ticket and keeps the answer. Only the public half of the key leaves the phone.
    public func pair(_ proposal: PairingProposal) async throws -> PairedDevice {
        let paired = try await Pairing.pair(proposal.link, device: device, key: try makeKey(), transport: transport)
        do { try store.save(paired) } catch { throw Problem.notSaved }
        return paired
    }

    /// Removes the pairing and this phone's key from this phone. The service still lists it until it is revoked there.
    public func forget() throws { try store.remove() }

    /// One plain sentence for the owner for whatever went wrong.
    public func sentence(for error: Error) -> String {
        switch error {
        case PairingLink.Failure.unreadable:
            "That is not a pairing code. On the Devices page of your private network, choose Add a phone or tablet and scan the code it shows."
        case PairingLink.Failure.notHTTPS, PairingLink.Failure.invalidHost:
            "That code does not name a safe address, so this phone did not contact it."
        case Problem.wrongScheme:
            "That code is for a different app. On the Devices page, choose Add a phone or tablet and scan that code."
        case Problem.wrongHost(let host):
            "That code is for \(host), not for \(privateHost), so this phone did not contact it."
        case Problem.notSaved:
            "The pairing worked but this phone could not keep it. Revoke this phone on the Devices page, then pair again."
        case PairingError.ticketRefused:
            "That code was already used or has run out. Choose Add a phone or tablet on the Devices page for a new one."
        case PairingError.unconfirmed:
            "The private network could not confirm the pairing, so it undid it. Choose Add a phone or tablet on the Devices page for a new code."
        case PairingError.refused, PairingError.invalidResponse:
            "The private network did not accept this pairing. Choose Add a phone or tablet on the Devices page for a new code and try again."
        default:
            "This phone could not reach your private network. Check that you are connected to it, then try again with a new code."
        }
    }
}
