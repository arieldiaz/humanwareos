// Builds only in the Xcode project generated from surfaces/ios/project.yml (see README.md).
import SwiftUI

@main
struct HumanwareWatchApp: App {
    @State private var center = WatchCaptureCenter.shared
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            WatchCaptureView(center: center)
                .onOpenURL { url in
                    if url == RecordLink.url { center.recordRequested() }
                }
                .onChange(of: phase, initial: true) { _, phase in
                    // Coming forward: start a requested recording, recover, and send now.
                    guard phase == .active else { return }
                    center.startRequestedRecording()
                    center.handOver(now: true)
                }
        }
        // Uploads finished while the app was suspended or not running: watchOS
        // launches it in the background, the session created at launch
        // delivers each result, and the task lasts until they are recorded.
        .backgroundTask(.urlSession) { identifier in
            await WatchCaptureCenter.shared.finishBackgroundEvents(identifier)
        }
        // The iPhone sent its credential, or removed it, while the app was not
        // running: the task lasts until it is stored.
        .backgroundTask(.watchConnectivity) {
            await WatchCaptureCenter.shared.settle()
        }
    }
}
