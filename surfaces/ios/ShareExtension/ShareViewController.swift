// NOT YET COMPILED. This file builds only in the Xcode project (see README.md).
#if canImport(UIKit)
import HumanwareKit
import HumanwareShared
import SwiftUI
import UIKit

/// The share extension's entry point: hosts `ShareView` over what was shared.
final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        let environment = try? CaptureEnvironment(configuration: .current(),
                                                  device: CaptureDevice(name: UIDevice.current.name, model: UIDevice.current.model))
        let host = UIHostingController(rootView: ShareView(providers: providers, environment: environment) { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil)
        })
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }
}
#endif
