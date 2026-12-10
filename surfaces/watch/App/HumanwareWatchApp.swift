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
                    // Coming forward: start a requested recording, recover, hand over, and send what the phone has not acknowledged.
                    guard phase == .active else { return }
                    center.startRequestedRecording()
                    center.handOver()
                }
        }
        // The phone sent receipts ("On iPhone", "Sent") while the app was not
        // running: watchOS launches it in the background, and the task lasts
        // until every one is applied, without the app being opened.
        .backgroundTask(.watchConnectivity) {
            await WatchCaptureCenter.shared.settle()
        }
    }
}
