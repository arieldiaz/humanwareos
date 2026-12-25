import Foundation
import HumanwareKit
import Observation

/// What Settings and the app coming forward use to send Apple Health to the instance. The reading and the
/// queueing are `HealthSyncer`'s (HumanwareKit, tested on macOS); this holds what the screen shows.
///
/// Apple Health is read-only here and needs no credential: the data travels as an ordinary capture
/// through the same durable queue, marked `health`. iOS never says whether read access was granted, so
/// the screen only ever says that it asked and what it last sent.
@MainActor @Observable
public final class HealthSync {
    public private(set) var state = HealthSyncState()
    /// A read is under way.
    public private(set) var working = false
    /// The last thing that went wrong, for the owner.
    public private(set) var problem: String?
    public let isAvailable: Bool

    @ObservationIgnored private let syncer: HealthSyncer
    @ObservationIgnored private let center: CaptureCenter

    public init(center: CaptureCenter) {
        self.center = center
        #if os(iOS)
        let reader: any HealthReading = HealthKitReader()
        #else
        let reader: any HealthReading = UnavailableHealthReader()
        #endif
        isAvailable = reader.isAvailable
        syncer = HealthSyncer(reader: reader, queue: center.environment.queue,
                              stateFile: center.environment.container.appendingPathComponent("health-sync.json"))
    }

    public func refresh() async {
        state = await syncer.state
    }

    /// Shows the system's read permission sheet. This records that it was asked, not what was answered.
    public func connect() async {
        working = true
        defer { working = false }
        do {
            try await syncer.connect()
            problem = nil
        } catch {
            problem = Self.sentence(error)
        }
        await refresh()
        await sync(now: true)
    }

    /// Reads and queues when it has been more than half an hour; called when the app comes forward.
    public func syncIfDue() async {
        await sync(now: false)
    }

    /// The Sync now row.
    public func syncNow() async {
        await sync(now: true)
    }

    /// The history row: sends every day Apple Health holds, from where an earlier try stopped, or from the start when it was
    /// finished and the owner asks again. The row shows how far it has got while it runs.
    public func sendHistory() async {
        await refresh()
        guard state.askedAt != nil, !working else { return }
        working = true
        defer { working = false }
        do {
            let queued = try await syncer.syncHistory(restart: state.historyDoneAt != nil) { [weak self] state in
                Task { @MainActor in self?.state = state }
            }
            problem = nil
            if queued > 0 {
                await center.refresh()
                center.send()
            }
        } catch {
            problem = Self.sentence(error)
        }
        await refresh()
    }

    private func sync(now: Bool) async {
        guard !working || now else { return }
        await refresh()
        guard state.askedAt != nil else { return }
        working = true
        defer { working = false }
        do {
            let queued = now ? try await syncer.syncNow() : try await syncer.syncIfDue()
            problem = nil
            if let queued, queued > 0 {
                await center.refresh()
                center.send()
            }
        } catch {
            problem = Self.sentence(error)
        }
        await refresh()
    }

    private static func sentence(_ error: any Error) -> String {
        switch error as? HealthSyncError {
        case .unavailable: "Apple Health is not available on this device."
        case .notAsked: "Connect Apple Health first."
        case .tooLarge(let bytes): "Apple Health holds more than one send can carry (\(bytes / 1_000_000) MB). Nothing was sent."
        case nil: "Apple Health could not be read: \(error.localizedDescription)"
        }
    }
}
