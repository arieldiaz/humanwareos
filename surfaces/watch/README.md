# HumanwareOS Watch app

The Watch's own recorder. It records on the Watch with the phone absent, keeps every recording on the Watch until the paired iPhone confirms it holds the same bytes, and hands it to the iPhone app, which delivers it through the capture queue ([../ios/README.md](../ios/README.md)). A complication, Siri and the Action button open it recording. It holds no credential and never talks to the service itself.

## Status: compiled, never run

- **Compiled with Xcode 27.2, zero errors:** the Watch app (with its record intent and WatchConnectivity background task) and its complication, against the watchOS 27.2 device SDK (`generic/platform=watchOS`, signing disabled) and the watchOS simulator SDK, and embedded in the iPhone app by `../ios/build-simulator.sh`.
- **Tested on macOS, in CI, with no Watch:** everything between the recording store and the capture queue lives in `surfaces/shared/HumanwareKit` (`WatchOutbox`, `WatchInbox`) behind two small protocols for WatchConnectivity, and is tested with a fake: transfer then acknowledgement then "Sent"; the Watch killed with SIGKILL after queuing a transfer and before the acknowledgement; the phone killed after receiving and before adopting, and after adopting and before acknowledging; a digest mismatch; a duplicate delivery; a lost acknowledgement re-sent; a transfer refused before activation; the phone absent; removal only after the window following acknowledgement; and the phone's background delivery reporting "Sent" to the Watch.
- **Not done:** nothing here has run on a Watch or in a watchOS simulator (none is installed on the build Mac). Recording from the Watch microphone, recording with the wrist down or the screen off, WatchConnectivity file transfer and receipts (not supported in the simulator), the background task that applies receipts with the app closed, the complication, the record intent from Siri or the Action button, playback, and the iPhone receiving a file are unproven.

## How a Watch recording travels

The Watch records exactly as the iPhone does (`VoiceRecorder` into a `RecordingStore`): a manifest with the capture's identity (time, this Watch's name and model, `watchos/<version> (<build>)`) is committed before the screen shows recording, then the audio is written as PCM that survives a kill. The Watch has one microphone, so it records mono: half of stereo, about 5.8 MB a minute if the microphone runs at 48 kHz (the rate is the hardware's); the sent file is upmixed to stereo, so nothing is lost. Nothing needs the phone, the network, a credential or location to start, record, stop, list or play.

After Stop the recording is encoded once to the sent M4A and handed to the outbox, which takes the same file by hard link, records its SHA-256 and size, and queues it with `WCSession.transferFile`, carrying the identity, duration, interruption and digest. The list shows each recording as **Saved on Watch**, **Saved on Watch · waiting for iPhone**, **On iPhone** once the phone confirms it holds those exact bytes, and **Sent** once the phone reports the service confirmed it.

On the phone, the delegate moves the received file into the App Group container before the callback returns, then the inbox checks its size and SHA-256, adopts it into the capture queue with the Watch's identity, and only then queues the acknowledgement with `transferUserInfo`, which the system delivers once the Watch app runs. A file whose digest does not match is dropped and not acknowledged. A file the queue already holds is acknowledged again without a second capture. When the service confirms it, the phone tells the Watch once, including when the confirmation arrives with the phone app in the background.

The Watch applies receipts without being opened. Receipts travel on `transferUserInfo`, and watchOS launches the app in the background to receive them ([WKWatchConnectivityRefreshBackgroundTask](https://developer.apple.com/documentation/watchkit/wkwatchconnectivityrefreshbackgroundtask), whose SwiftUI form is `.backgroundTask(.watchConnectivity)`). Apple asks that the task end only after the session is activated and `hasContentPending` is false; the app's task returns once that holds and every receipt it received is applied to the outbox, or after 20 seconds.

The Watch keeps its original until the phone acknowledges its identity and digest, and for 7 days after (`WatchOutbox.retention`); nothing unacknowledged is removed automatically. A transfer the system no longer carries without an acknowledgement is sent again at the next launch, reconnect or return to the app, at most every 10 minutes (`WatchOutbox.resendInterval`).

Free storage: the Watch refuses to start below 150 MB and stops cleanly below 75 MB (`RecordingStore`, watchOS values). The floor leaves room to encode a full hour's M4A (about 52 MB); the start threshold leaves about 13 minutes of mono PCM above it.

## Background recording

Apple documents three background sessions for a Watch app, audio, location and workout, each started in the foreground and continuing after the wrist drops, with the app shown again on wrist raise ([Enabling Background Sessions](https://developer.apple.com/documentation/watchkit/enabling-background-sessions), [Background execution](https://developer.apple.com/documentation/watchkit/background-execution)). The audio mode's documentation and the watchOS 27.2 SDK headers describe playback only; neither says microphone capture continues. Extended runtime sessions (self care, mindfulness, physical therapy, smart alarm) must match the app's purpose, and none is voice recording ([Using extended runtime sessions](https://developer.apple.com/documentation/watchkit/using-extended-runtime-sessions)). So the app declares the `audio` background mode (`UIBackgroundModes`), starts recording only in the foreground, and uses no extended runtime session. Whether recording continues with the wrist down is unproven until it is tried on a Watch. If watchOS stops the microphone, the recording ends as interrupted at the saved duration; if it kills the app, the next launch recovers it.

## Complication and intent

`Complication/` is a WidgetKit accessory complication (circular, corner, inline, rectangular). A tap opens the app with `humanware-watch://record`, and the app starts recording. `RecordOnWatchIntent` does the same for Siri ("Record with …"), Shortcuts, and the Action button on a Watch that has one (assigned through a shortcut): it opens the app (`openAppWhenRun`), which starts recording once it is on screen. Neither can start the microphone with the app closed, because watchOS starts a background session only from the app in the foreground.

## Build

The Watch targets are in the iPhone app's XcodeGen project (`../ios/project.yml`); `../ios/build-simulator.sh` builds them embedded in the iPhone app. To compile only the Watch app, from `surfaces/ios` after `xcodegen generate --spec project.yml` with a `Config/Instance.xcconfig` in place:

```sh
xcodebuild -project Humanware.xcodeproj -scheme HumanwareWatch -destination 'generic/platform=watchOS' CODE_SIGNING_ALLOWED=NO build
```

Use `'generic/platform=watchOS Simulator'` for the simulator SDK. The Watch app is installed from the iPhone app; it has no settings of its own. Its icon is generated by `../ios/build-testflight.sh` from the same source image as the iPhone's.
