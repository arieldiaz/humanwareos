// NOT YET COMPILED. This file builds only in the Xcode project (see README.md).
import AppIntents
import SwiftUI
import WidgetKit

@main
struct HumanwareWidgets: WidgetBundle {
    var body: some Widget { CaptureControl() }
}

/// The one-press capture control for Control Center, the Lock Screen and the
/// Action button. It runs the same intent as the app's shortcut, which opens
/// the app already recording. The extension compiles
/// Sources/HumanwareApp/CaptureIntents.swift so the intent type is the app's own.
struct CaptureControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "humanware.capture") {
            ControlWidgetButton(action: StartCaptureIntent()) {
                Label("Capture", systemImage: "mic.fill")
            }
        }
        .displayName("Capture")
        .description("Start a voice note for your inbox.")
    }
}
