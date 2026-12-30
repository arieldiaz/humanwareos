// Builds only in the Xcode project (see README.md), not in the Swift package.
import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct HumanwareWidgets: WidgetBundle {
    var body: some Widget {
        CaptureControl()
        KeyboardControl()
        PhotoControl()
        MealControl()
        NoteControl()
        CaptureWidget()
        VoiceLockWidget()
        PhotoLockWidget()
        TodayLockWidget()
        RecordingLiveActivity()
    }
}

struct KeyboardControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "humanware.keyboard.dictate") {
            ControlWidgetButton(action: KeyboardDictationIntent()) {
                Label("Dictate", systemImage: "keyboard")
            }
        }
        .displayName("Dictate")
        .description("Start local dictation after tapping the keyboard microphone.")
    }
}

/// The one-press capture control for Control Center, the Lock Screen and the
/// Action button. Its symbol is the app's own: a microphone on the hub of a
/// ship's wheel (`Assets.xcassets`), so it is not taken for the system's. It runs the recording intent, which starts recording in the
/// app's process without opening the app. The extension compiles
/// Sources/HumanwareApp/CaptureIntents.swift so the intent type is the app's own.
struct CaptureControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "humanware.capture") {
            ControlWidgetButton(action: StartCaptureIntent()) {
                Label("Capture", image: "helm.mic")
            }
        }
        .displayName("Capture")
        .description("Record a voice note for your inbox.")
    }
}

/// The three controls that open the app: the camera, the camera for a meal,
/// and the note field. Each runs `OpenCaptureIntent`, which the system
/// performs in the app after bringing it forward.
struct PhotoControl: ControlWidget {
    var body: some ControlWidgetConfiguration { openControl(.photo, "Take a photo to send to your inbox.") }
}

struct MealControl: ControlWidget {
    var body: some ControlWidgetConfiguration { openControl(.meal, "Photograph a meal for your meal log.") }
}

struct NoteControl: ControlWidget {
    var body: some ControlWidgetConfiguration { openControl(.note, "Type a note for your inbox.") }
}

@MainActor
private func openControl(_ action: CaptureAction, _ description: LocalizedStringResource) -> some ControlWidgetConfiguration {
    StaticControlConfiguration(kind: "humanware.open.\(action.rawValue)") {
        ControlWidgetButton(action: OpenCaptureIntent(action)) {
            // Take Photo has the wheel, as Capture does; the other two keep the system's symbols.
            if action == .photo {
                Label(action.title, image: "helm.camera")
            } else {
                Label(action.title, systemImage: action.symbol)
            }
        }
    }
    .displayName(LocalizedStringResource(stringLiteral: action.title))
    .description(description)
}

/// Shown for as long as a recording runs, wherever it was started: the
/// elapsed time and Stop, on the Lock Screen and in the Dynamic Island. Stop
/// runs `StopCaptureIntent` in the app's process; a tap elsewhere opens the
/// app on the same recording.
struct RecordingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivityAttributes.self) { context in
            HStack(spacing: 12) {
                Image(systemName: "mic.fill").foregroundStyle(.red).font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Recording").font(.headline)
                    Elapsed(since: context.state.startedAt).font(.title3)
                }
                Spacer()
                StopButton()
            }
            .padding()
            .activityBackgroundTint(Color.black.opacity(0.6))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label("Recording", systemImage: "mic.fill").foregroundStyle(.red)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Elapsed(since: context.state.startedAt).frame(maxWidth: 80)
                }
                DynamicIslandExpandedRegion(.bottom) { StopButton() }
            } compactLeading: {
                Image(systemName: "mic.fill").foregroundStyle(.red)
            } compactTrailing: {
                Elapsed(since: context.state.startedAt).frame(maxWidth: 52)
            } minimal: {
                Image(systemName: "mic.fill").foregroundStyle(.red)
            }
        }
    }
}

/// Counts up on the device from the microphone's start, with no updates from the app.
private struct Elapsed: View {
    let since: Date
    var body: some View {
        Text(timerInterval: since...Date.distantFuture, countsDown: false).monospacedDigit()
    }
}

private struct StopButton: View {
    var body: some View {
        Button(intent: StopCaptureIntent()) {
            Label("Stop", systemImage: "stop.fill")
        }
        .tint(.red)
        .accessibilityLabel("Stop and save")
    }
}
