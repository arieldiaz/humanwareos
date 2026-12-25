// Builds only in the Xcode project (see README.md), not in the Swift package.
import HumanwareKit
import HumanwareShared
import SwiftUI
import UIKit

@main
struct HumanwareIOSApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup {
            switch delegate.runtime {
            case .success(let runtime): RootView(center: runtime.center, onFeed: { runtime.watch.relay($0) })
            case .failure(let error): ConfigurationProblemView(detail: String(describing: error))
            }
        }
    }
}

/// Everything that lives as long as the app process: capture, the upload
/// session and the link that gives the Watch this iPhone's credential. Built
/// at launch, before any screen, and also when iOS launches the app in the
/// background for a recording intent or a finished upload, which may never
/// show a screen.
@MainActor
struct AppRuntime {
    let center: CaptureCenter
    let watch: WatchCredentialLink

    init() throws {
        let environment = try CaptureEnvironment(configuration: .current(),
                                                 device: CaptureDevice(name: UIDevice.current.name, model: UIDevice.current.model))
        let watch = WatchCredentialLink(credentials: environment.credentials)
        self.watch = watch
        center = CaptureCenter(environment: environment, credentialChanged: { watch.sync() })
        CaptureIntentTarget.current = center
        watch.activate()
    }
}

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    private(set) lazy var runtime = Result { try AppRuntime() }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        _ = runtime
        // The Home Screen quick actions. iOS keeps them once set, so they show while the app is not running.
        application.shortcutItems = CaptureAction.allCases.map {
            UIApplicationShortcutItem(type: $0.rawValue, localizedTitle: $0.title, localizedSubtitle: nil,
                                      icon: UIApplicationShortcutIcon(systemImageName: $0.symbol))
        }
        return true
    }

    /// Quick actions are delivered to a scene delegate, never to the app delegate, so the scene gets one.
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }

    /// iOS relaunched or resumed the app because uploads finished while it was
    /// suspended or not running. The session is already listening (it was
    /// created at launch); the handler is called once every result is recorded.
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        let done = UncheckedHandler(completionHandler)
        guard case .success(let runtime) = runtime else { completionHandler(); return }
        runtime.center.handleBackgroundEvents(session: identifier) { done.call() }
    }
}

/// Receives a Home Screen quick action, at launch or while the app is running,
/// and passes it to `CaptureCenter`, which the Capture screen follows. SwiftUI
/// still owns the window.
@MainActor
final class SceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        if let item = options.shortcutItem { open(item) }
    }

    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        completionHandler(open(shortcutItem))
    }

    @discardableResult
    private func open(_ item: UIApplicationShortcutItem) -> Bool {
        guard let action = CaptureAction(rawValue: item.type), let center = CaptureIntentTarget.current else { return false }
        center.open(action)
        return true
    }
}

/// The system's completion handler, called once on the main thread.
private struct UncheckedHandler: @unchecked Sendable {
    let call: () -> Void
    init(_ call: @escaping () -> Void) { self.call = call }
}
