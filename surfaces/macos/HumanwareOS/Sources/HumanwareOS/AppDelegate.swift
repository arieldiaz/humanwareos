import AppKit
import Capture
import Carbon.HIToolbox
import HumanwareKit
import Sparkle

/// Thin app delegate: stands up the status-item menu controller, capture
/// (`MacCapture` over a background upload session), Settings, and the ⌥Space
/// (capture), ⌃⌥T (tags menu) and optional Record Audio Note global hotkeys.
/// All UI is stock AppKit inside `StatusMenuController`.
///
/// `⌥Space` behavior depends on whether the in-menu capture field can take
/// keystrokes during menu tracking. AppKit does not deliver key events to a menu
/// item's custom view while the menu is open, so by default `⌥Space` routes to a
/// minimal borderless stock field (`CaptureField`) and left/right-click shows the
/// real menu — the build brief's sanctioned fallback. Set `useInMenuCapture` if a
/// focus diagnostic proves the in-menu field works on this OS.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controller: StatusMenuController!
    private var captureField: CaptureField!
    private var hotKey: HotKey?
    private var tagHotKey: HotKey?
    private var recordHotKey: HotKey?
    private var updaterController: SPUStandardUpdaterController!
    private var capture: MacCapture!
    private var uploads: BackgroundUploadSession!
    private var settings: SettingsWindow?
    private let recordShortcut = RecordShortcut()

    /// If true, ⌥Space opens the menu and focuses the in-menu field. If false
    /// (default — AppKit doesn't route key events to menu item views), ⌥Space
    /// shows the borderless stock capture field instead.
    var useInMenuCapture = false

    /// Set by `--diagnose-menu-focus`: run the in-menu field focus test and exit.
    var diagnoseMenuFocus = false

    /// Set by `--show-menu`: open the menu and hold it for a headless screenshot.
    var showMenuOnLaunch = false

    /// Set by `--show-capture`: open the floating input for a visual check.
    var showCaptureOnLaunch = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let isVisualDiagnostic = diagnoseMenuFocus || showMenuOnLaunch || showCaptureOnLaunch
        updaterController = SPUStandardUpdaterController(
            startingUpdater: !isVisualDiagnostic,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        controller = StatusMenuController()
        controller.onCheckForUpdates = { [weak self] in
            self?.updaterController.checkForUpdates(nil)
        }

        if diagnoseMenuFocus {
            controller.focusDiagnostics(outPath: "/tmp/humanwareos-menu-focus.txt")
            return
        }

        // One background session for the app's lifetime. It reports uploads
        // that finished while the app was not running as soon as it exists.
        uploads = BackgroundUploadSession(identifier: (Bundle.main.bundleIdentifier ?? "com.humanwareos.menubar") + ".capture-uploads",
                                          sharedContainer: nil)
        capture = MacCapture(directory: MacCapture.defaultDirectory, device: MacCapture.thisMac(),
                             clientLabel: MacCapture.clientLabel(info: Bundle.main.infoDictionary ?? [:]),
                             pairing: KeychainPairingStore(), session: uploads)
        let capture = capture!
        uploads.activate { await capture.handle($0) }
        Task { await capture.start() }

        captureField = CaptureField(capture: capture)
        controller.includeCaptureFieldInMenu = useInMenuCapture
        controller.onCaptureRequested = { [weak self] in
            guard let self else { return }
            self.captureField.present(relativeTo: self.controller.statusButton)
        }
        controller.onSubmitNote = { [weak self] in self?.captureField.send($0) }
        controller.onRecordAudioNote = { [weak self] in self?.captureField.toggleRecording() }
        controller.isRecordingAudioNote = { capture.isRecording }
        controller.onOpenSettings = { [weak self] in self?.openSettings() }

        hotKey = HotKey(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey)) { [weak self] in
            self?.triggerCapture()
        }

        // ⌃⌥T opens the menu, where the Tags section starts and stops tags.
        tagHotKey = HotKey(keyCode: UInt32(kVK_ANSI_T), modifiers: UInt32(controlKey | optionKey)) { [weak self] in
            self?.controller.openMenu()
        }
        _ = applyRecordShortcut()

        for url in pendingLinks { openPairingLink(url) }
        pendingLinks = []

        if showMenuOnLaunch {
            // Called from the launch callback (not a GCD work item) so the
            // window-id capture scheduled inside can drain during menu tracking.
            controller.showMenuForScreenshot(outPath: "/tmp/humanwareos-menu-window.txt")
        } else if showCaptureOnLaunch {
            captureField.present(relativeTo: controller.statusButton)
            NSLog("HumanwareOS: capture window id \(captureField.windowNumber)")
        }
    }

    /// Registers the owner's Record Audio Note shortcut, if there is one. False when macOS refuses it.
    private func applyRecordShortcut() -> Bool {
        recordHotKey = nil
        guard let combo = recordShortcut.current else { return true }
        let hotKey = HotKey(keyCode: combo.keyCode, modifiers: combo.modifiers) { [weak self] in
            self?.captureField.toggleRecording()
        }
        recordHotKey = hotKey.registered ? hotKey : nil
        return hotKey.registered
    }

    /// Pairing links that arrived before capture existed.
    private var pendingLinks: [URL] = []

    /// The Devices page opens `humanwareos-mac://pair?…`. Any web page can open
    /// that address, so `MacCapture.pair` does nothing until the owner confirms
    /// the origin it names.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if capture == nil { pendingLinks.append(url) } else { openPairingLink(url) }
        }
    }

    private func openPairingLink(_ url: URL) {
        let capture = capture!
        Task { @MainActor in
            do {
                guard let paired = try await capture.pair(url, confirm: PairingPrompt.ask) else { return }
                settings?.refresh()
                PairingPrompt.tell("This Mac is paired", "Helm sends this Mac’s notes and audio notes to \(paired.captureHost), signed with a key that stays on this Mac.")
            } catch PairingLink.Failure.unreadable {
                NSLog("HumanwareOS: ignored an unreadable pairing link")
            } catch PairingLink.Failure.notHTTPS {
                PairingPrompt.tell("Pairing refused", "The pairing link did not name an https address, so Helm did not contact it.")
            } catch PairingLink.Failure.invalidHost {
                PairingPrompt.tell("Pairing refused", "The pairing link named a host with characters a host name does not have, so Helm did not contact it.")
            } catch PairingError.unconfirmed {
                PairingPrompt.tell("Pairing could not be confirmed, try again", "The private domain could not post its notice of this pairing, so it undid it. Click Add this Mac on the Devices page again.")
            } catch PairingError.ticketRefused {
                PairingPrompt.tell("Pairing link expired", "That link was already used or is too old. Click Add this Mac on the Devices page again.")
            } catch {
                PairingPrompt.tell("Pairing failed", "Helm could not pair with the private domain: \(error.localizedDescription)")
            }
        }
    }

    private func openSettings() {
        if settings == nil {
            settings = SettingsWindow(capture: capture, shortcut: recordShortcut) { [weak self] in
                self?.applyRecordShortcut() ?? false
            }
        }
        settings?.present()
    }

    private func triggerCapture() {
        if useInMenuCapture {
            controller.openMenu()
            controller.focusCaptureField()
        } else {
            captureField.hotKeyPressed(relativeTo: controller.statusButton)
        }
    }
}
