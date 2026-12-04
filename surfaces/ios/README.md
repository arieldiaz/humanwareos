# HumanwareOS iOS app

A thin native shell for the phone: capture, a glance, and the open-thread list. It carries the Watch app ([../watch/README.md](../watch/README.md)) and receives the Watch's recordings. It is a client of capture intake ([docs/voice-channel.md](../../docs/voice-channel.md)) and of the thread list in [services/ingest](../../services/ingest). It holds no memory, rules or agent logic; it queues for delivery and caches for display.

## Status: builds for the simulator, never run on a device

- **Built with Xcode 27.2:** the app, the widget extension and the share extension, with the Watch app and its complication embedded, for the iPhone simulator and for the iPhoneOS SDK (unsigned), from the project XcodeGen generates. `surfaces/shared/HumanwareKit`, which holds the recording engine and the Watch relay, also builds for the watchOS simulator and device SDKs.
- **Tested on macOS, in CI, with no microphone:** the recording engine is killed with SIGKILL at random moments while recording synthetic stereo audio, immediately after Stop, and between Stop and hand-over to the queue, then recovered; an hour of synthetic audio is recorded faster than real time and encoded. Recovery, queue adoption, delivery from the file, the 30-day backup window, and the orphan sweep have unit tests, and so does receiving from the Watch (see the Watch README). `Sources/HumanwareShared` has unit tests too.
- **Seen in the simulator:** the app launched on the Capture screen; with a saved recording and a recording killed mid-capture placed in its App Group container, the next launch recovered both, handed them to the queue, and listed them as saved and interrupted with their durations. With the Watch receiver activating at launch, the app launched and kept running.
- **Not done:** nothing here has run on a device. Recording from the microphone (in the simulator or on a phone), recording with the screen locked or the app in the background, stereo capture from the built-in microphones, interruptions by a call, location, the Action button, the Lock Screen control, Siri, the camera, the share sheet and the Keychain on a real phone are unproven. Receiving a recording from a Watch has never run (WatchConnectivity file transfer needs a paired Watch and phone). A delivery to the edge has not been exercised. `build-testflight.sh` has never run: it needs the App Store Connect app record and API key.

## Layout

- `Sources/HumanwareShared`: used by the app and the share extension. Everything the instance supplies is read here, from Info.plist.
- `Sources/HumanwareApp`: three screens (Capture, Today, Threads), device enrollment, `StartCaptureIntent`, which the Action button, Control Center, the Lock Screen, Siri and Shortcuts all run, and `WatchReceiver`, which receives the Watch's recordings.
- `ShareExtension`: the share sheet for links, photos, PDFs and text.
- `Widgets`: the capture control.
- `App`: the app's entry point, Info.plist and asset catalog.
- `Config`: build settings. `Instance.xcconfig` is the instance's and is not in source control.
- `Package.swift`: lets the first three folders build on macOS as a check. The app itself is built from `project.yml`, which also defines the Watch app and complication from `../watch`.

## How a capture travels

A voice note is saved on the phone from its first second. Before the screen shows "recording", a manifest with the capture's identity (time, device, build, context) is committed in `recordings/` in the App Group container; the audio is then written beside it as it arrives, as PCM in a CAF file that is valid at every moment and flushed to storage about once a second. The directory is excluded from device backups and stays writable while the phone is locked. Locking the phone or leaving the app does not stop recording. A call, another app taking the microphone, a microphone change, low storage, or a failed write ends the recording as interrupted, keeping everything up to that point; it never resumes silently. If the app is killed, the next launch recovers the recording as interrupted at its real duration.

Stop means saved on this device. After that, the recording is encoded once to the file that is sent (stereo AAC, 44.1 kHz, 114 kbps, about 52 MB an hour) and the queue adopts that file by hard link; the same bytes go on every retry. The place, looked up once recording has started and never waited for, rides along if it arrived in time.

A recording made on the Watch arrives by WatchConnectivity, is checked against the digest the Watch sent, and joins the queue with the Watch's identity and time; only then does the phone tell the Watch it has it, and later that it was sent (see the Watch README).

Every capture, from any entry point, is in the queue in the App Group container before anything is sent. The queue delivers oldest first, streaming each request from a file; a retry sends the identical request, and capture intake recognizes it by its capture id, so nothing arrives twice. A capture the service refuses is shown with the reason, can be retried, and no longer blocks the rest. With no credential on the device, captures wait and nothing is lost. The device keeps a backup, not a library: an original stays until the service confirms it and for 30 days after, then is removed. Nothing unconfirmed is ever removed automatically; deleting one takes an explicit, warned choice on the Capture screen, which lists recordings with play and retry.

## Configure

The instance supplies its name, bundle identifier, developer team, hosts and capture contexts in an xcconfig file; see `Config/Instance.example.xcconfig`. The device credential is not build configuration: each device gets its own by scanning an enrollment code, and keeps it in the Keychain.

## Test

Run from the repository root:

```sh
surfaces/shared/swift-test.sh surfaces/shared/HumanwareKit
surfaces/shared/swift-test.sh surfaces/ios
```

## Build

Needs Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
surfaces/ios/build-simulator.sh <instance xcconfig> "iPhone 18 Pro"
```

builds for the simulator, with the Watch app built for the watchOS simulator SDK and embedded, ad-hoc signed so the App Group entitlement is present, and installs and launches the iPhone app. Omit the simulator name to build only. Without the entitlements the app starts on a "not configured" screen. The Watch app's own build command is in [../watch/README.md](../watch/README.md).

`build-testflight.sh` generates the project, archives the app with its Watch app, and uploads to TestFlight internal testing with an App Store Connect API key taken from the environment. Compare `StartCaptureIntent`, which opens the app, with a recording intent that stays in the background (`AudioRecordingIntent` with a Live Activity) on a device. The app icons are not in source control; the build script generates the iPhone and Watch icons from the instance's source image, so a simulator build shows the missing-icon warnings.
