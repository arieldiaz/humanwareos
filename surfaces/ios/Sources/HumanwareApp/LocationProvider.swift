import CoreLocation
import Foundation
import HumanwareKit

/// A best-effort place for a capture. It never delays one: it is asked for
/// after the capture is committed and gives up after the timeout.
public enum LocationProvider {
    public static func current(timeout: Duration = .seconds(2)) async -> CaptureLocation? {
        await withTaskGroup(of: CaptureLocation?.self) { group in
            group.addTask { await fix() }
            group.addTask { try? await Task.sleep(for: timeout); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private static func fix() async -> CaptureLocation? {
        do {
            for try await update in CLLocationUpdate.liveUpdates() {
                guard let location = update.location else { continue }
                let place = try? await CLGeocoder().reverseGeocodeLocation(location).first
                return CaptureLocation(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude,
                                       city: place?.locality, state: place?.administrativeArea, name: place?.name)
            }
        } catch {}
        return nil
    }
}
