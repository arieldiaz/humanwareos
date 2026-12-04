// Builds only in the Xcode project (see README.md), not in the Swift package.
import HumanwareKit
import HumanwareShared
import SwiftUI
import UIKit

@main
struct HumanwareIOSApp: App {
    private let environment: Result<CaptureEnvironment, any Error>
    /// Receives recordings from the Watch; activated before any screen exists.
    private let watch: WatchReceiver?

    init() {
        environment = Result {
            try CaptureEnvironment(configuration: .current(),
                                   device: CaptureDevice(name: UIDevice.current.name, model: UIDevice.current.model))
        }
        watch = (try? environment.get()).map(WatchReceiver.init(environment:))
        watch?.activate()
    }

    var body: some Scene {
        WindowGroup {
            switch environment {
            case .success(let environment): RootView(environment: environment, watchInbox: watch?.inbox)
            case .failure(let error): ConfigurationProblemView(detail: String(describing: error))
            }
        }
    }
}
