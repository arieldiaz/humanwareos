// Builds only in the Xcode project generated from surfaces/ios/project.yml (see README.md).
import SwiftUI

@main
struct HumanwareWatchApp: App {
    @State private var center = WatchCaptureCenter()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            WatchCaptureView(center: center)
                .onOpenURL { url in
                    if url == RecordLink.url { center.recordRequested() }
                }
                .onChange(of: phase, initial: true) { _, phase in
                    // Coming forward: recover, hand over, and send what the phone has not acknowledged.
                    if phase == .active { center.handOver() }
                }
        }
    }
}
