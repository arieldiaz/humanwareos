import AppKit
import ApplicationServices
import TimeTracking

/// Reads what the Mac has in front, using only stock system calls: the frontmost
/// application from `NSWorkspace`, its focused window's title through the
/// Accessibility API, seconds since the last input from the event source, and the
/// lock, sleep and wake notifications. It decides nothing; `ActivityTracker` turns
/// readings into spans.
///
/// Without the Accessibility permission the title is nil and everything else
/// still works, so tracking never stops for want of it.
final class ActivitySampler: ActivitySource {
    private var locked: Bool
    private var asleep = false
    private var tokens: [(center: NotificationCenter, token: NSObjectProtocol)] = []

    /// Called on the main thread when the lock, sleep or wake state changes, so the
    /// owner can sample immediately instead of waiting for the next timer tick.
    var onStateChange: (() -> Void)?

    init() {
        // The lock notifications only announce changes; ask once for the state at start.
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        locked = (session?["CGSSessionScreenIsLocked"] as? Bool) ?? false

        let distributed = DistributedNotificationCenter.default()
        let workspace = NSWorkspace.shared.notificationCenter
        observe(distributed, Notification.Name("com.apple.screenIsLocked")) { $0.locked = true }
        observe(distributed, Notification.Name("com.apple.screenIsUnlocked")) { $0.locked = false }
        observe(workspace, NSWorkspace.willSleepNotification) { $0.asleep = true }
        observe(workspace, NSWorkspace.didWakeNotification) { $0.asleep = false }
    }

    deinit {
        for entry in tokens { entry.center.removeObserver(entry.token) }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ change: @escaping (ActivitySampler) -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            change(self)
            self.onStateChange?()
        }
        tokens.append((center, token))
    }

    /// Whether this app may read window titles. Never prompts.
    static var hasAccessibilityAccess: Bool { AXIsProcessTrusted() }

    func read(excluding: Set<String>) -> ActivityReading {
        let app = NSWorkspace.shared.frontmostApplication
        var title: String?
        if let app, !excluding.contains(app.bundleIdentifier ?? "") {
            title = Self.focusedWindowTitle(of: app.processIdentifier)
        }
        // Any keyboard, pointer or scroll event counts as input.
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        return ActivityReading(bundleId: app?.bundleIdentifier, appName: app?.localizedName, windowTitle: title,
                               idleSeconds: idle, isLocked: locked, isAsleep: asleep)
    }

    /// The title of the focused window, or nil without permission, a window or a title.
    /// The short timeout keeps an unresponsive application from stalling the main thread.
    private static func focusedWindowTitle(of pid: pid_t) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.25)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window, CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        var title: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &title) == .success,
              let text = title as? String, !text.isEmpty else { return nil }
        return text
    }
}
