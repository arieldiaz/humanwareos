# HumanwareOS iOS app

A thin native shell for the phone: capture, a glance, and the open-thread list. It is a client of capture intake ([docs/voice-channel.md](../../docs/voice-channel.md)) and of the thread list in [services/ingest](../../services/ingest). It holds no memory, rules or agent logic; it queues for delivery and caches for display.

## Status: builds for the simulator, never run on a device

- **Built with Xcode 27.2:** the app, the widget extension and the share extension, for the iPhone simulator and for the iPhoneOS SDK (unsigned), from the project XcodeGen generates. The app launched in the iPhone 18 Pro simulator and showed the Capture screen with the Inbox, Life and Works switch.
- **Tested:** `Sources/HumanwareShared` and `surfaces/shared/HumanwareKit` have unit tests, which CI runs on macOS.
- **Not done:** nothing here has run on a device, so the Action button, the Lock Screen control, Siri, recording, location, the camera, the share sheet and the Keychain on a real phone are unproven. A recording, a photo, an enrollment scan and a delivery to the edge have not been exercised in the simulator either. `build-testflight.sh` has never run: it needs the App Store Connect app record and API key.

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

## Build

Needs Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
surfaces/ios/build-simulator.sh <instance xcconfig> "iPhone 18 Pro"
```

builds for the simulator, ad-hoc signed so the App Group entitlement is present, and installs and launches the app. Omit the simulator name to build only. Without the entitlements the app starts on a "not configured" screen.

`build-testflight.sh` generates the project, archives, and uploads to TestFlight internal testing with an App Store Connect API key taken from the environment. Compare `StartCaptureIntent`, which opens the app, with a recording intent that stays in the background (`AudioRecordingIntent` with a Live Activity) on a device. The app icon is not in source control; the build script generates it from the instance's source image, so a simulator build shows the missing-icon warning.
