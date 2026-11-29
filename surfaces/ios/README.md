# HumanwareOS iOS app

A thin native shell for the phone: capture, a glance, and the open-thread list. It is a client of capture intake ([docs/voice-channel.md](../../docs/voice-channel.md)) and of the thread list in [services/ingest](../../services/ingest). It holds no memory, rules or agent logic; it queues for delivery and caches for display.

## Status: not yet built for iOS

This was written on a machine without Xcode. What has and has not been checked:

- **Compiled and tested on macOS:** `Sources/HumanwareShared` (configuration, Keychain credential, enrollment code, share-sheet items) and the shared package [`../shared/HumanwareKit`](../shared/HumanwareKit) (capture client, durable offline queue, thread feed). CI runs both test suites.
- **Compiled on macOS, never run:** `Sources/HumanwareApp` (screens, recorder, stores, the capture intent) and `ShareExtension/ShareView.swift`. Code inside `#if os(iOS)` in those folders has not been compiled at all.
- **Never compiled:** `App/`, `Widgets/`, `ShareExtension/ShareViewController.swift`, `project.yml`, and `build-testflight.sh`. Each says so at its top. Nothing has run on a device.

Remove each notice when that part has built and been checked on a phone.

## Layout

- `Sources/HumanwareShared`: used by the app and the share extension. Everything the instance supplies is read here, from Info.plist.
- `Sources/HumanwareApp`: three screens (Capture, Today, Threads), device enrollment, and `StartCaptureIntent`, which the Action button, Control Center, the Lock Screen, Siri and Shortcuts all run.
- `ShareExtension`: the share sheet for links, photos, PDFs and text.
- `Widgets`: the capture control.
- `App`: the app's entry point, Info.plist and asset catalog.
- `Config`: build settings. `Instance.xcconfig` is the instance's and is not in source control.
- `Package.swift`: lets the first three folders build on macOS as a check. The app itself is built from `project.yml`.

## How a capture travels

Every capture, from any entry point, is written to the queue in the App Group container before anything is sent. The queue delivers oldest first; a retry sends the identical request, and capture intake recognizes it by its capture id, so nothing arrives twice. A capture the service refuses is shown with the reason and no longer blocks the rest. With no credential on the device, captures wait and nothing is lost.

## Configure

The instance supplies its name, bundle identifier, developer team, hosts and capture contexts in an xcconfig file; see `Config/Instance.example.xcconfig`. The device credential is not build configuration: each device gets its own by scanning an enrollment code, and keeps it in the Keychain.

## Test

Run from the repository root:

```sh
surfaces/shared/swift-test.sh surfaces/shared/HumanwareKit
surfaces/shared/swift-test.sh surfaces/ios
```

## Build (untested)

Needs Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen). `build-testflight.sh` generates the project, archives, and uploads to TestFlight internal testing with an App Store Connect API key taken from the environment. The first real build should also compare `StartCaptureIntent`, which opens the app, with a recording intent that stays in the background (`AudioRecordingIntent` with a Live Activity).
