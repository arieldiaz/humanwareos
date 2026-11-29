// NOT YET COMPILED. This file builds only in the Xcode project (see README.md).
import HumanwareKit
import HumanwareShared
import SwiftUI
import UIKit

@main
struct HumanwareIOSApp: App {
    private let environment: Result<CaptureEnvironment, any Error>

    init() {
        environment = Result {
            try CaptureEnvironment(configuration: .current(),
                                   device: CaptureDevice(name: UIDevice.current.name, model: UIDevice.current.model))
        }
    }

    var body: some Scene {
        WindowGroup {
            switch environment {
            case .success(let environment): RootView(environment: environment)
            case .failure(let error): ConfigurationProblemView(detail: String(describing: error))
            }
        }
    }
}
