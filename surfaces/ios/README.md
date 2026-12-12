# HumanwareOS iOS app

A thin native shell for the phone: capture, a glance, and the open-thread list. It carries the Watch app ([../watch/README.md](../watch/README.md)) and receives the Watch's recordings. It is a client of capture intake ([docs/voice-channel.md](../../docs/voice-channel.md)) and of the thread list in [services/ingest](../../services/ingest). It holds no memory, rules or agent logic; it queues for delivery and caches for display.

## Status: builds for the simulator and the device SDK, never run on a device

- **Built with Xcode 27.2, zero errors:** the app, the widget extension (the capture control and the recording Live Activity) and the share extension, with the Watch app and its complication embedded, for the iPhone simulator (iOS 27.2 SDK) and for the iPhoneOS 27.2 SDK (unsigned), from the project XcodeGen generates. `surfaces/shared/HumanwareKit`, which holds the recording engine, the capture queue and its background delivery, and the Watch relay, also builds for the watchOS SDKs.
- **Tested on macOS, in CI, with no microphone and no network:** the recording engine is killed with SIGKILL at random moments while recording synthetic stereo audio, immediately after Stop, while encoding a 15-minute note, and between Stop and hand-over to the queue, then recovered; an hour of synthetic audio is recorded faster than real time and encoded. Background delivery is tested against a fake of the system's upload daemon that outlives the app's "processes": an upload that finishes while the app is suspended is recorded at relaunch; a relaunch with an upload still out does not send it again; a task the system dropped is sent again once; a confirmation that arrives after reconciliation still counts; accepted, duplicate, refused, unauthorized and transient answers; two processes never upload the same item; a Watch recording's confirmation is reported to the Watch; body files never outlive their uploads. Recovery, queue adoption, the 30-day backup window, the orphan sweep and the refusal to record when storage cannot be written have unit tests, and so does receiving from the Watch (see the Watch README). `Sources/HumanwareShared` has unit tests too.
- **Seen in the simulator:** the Capture screen with Photo, Camera and Meal, and the photo composer opened on a generated photo marked Meal, with its time, note and Dictate button; choosing or taking a photo, dictation and sending from the composer have not been exercised there or on a device. The app launched on the Capture screen; with a saved recording and a recording killed mid-capture placed in its App Group container, the next launch recovered both, handed them to the queue, and listed them as saved and interrupted with their durations. With the background upload session created at launch and the Watch receiver activated, the app launched and kept running; with no credential, nothing was handed to the session and the queued captures stayed. The intent metadata Xcode extracted lists `StartCaptureIntent` as an audio-recording and Live Activity intent that does not open the app, and `OpenCaptureIntent` as one that opens it. A long press on the app's icon listed Take Photo, Voice Note, Log Meal and Quick Note in that order; driven by a throwaway UI test, Quick Note brought the keyboard up on the note field with the app running and from a cold launch, Log Meal from a cold launch opened the picker (the simulator has no camera) and then the composer marked Meal, Take Photo with the app left on Today opened the picker, then the composer, and left the app on Capture, and Voice Note from a cold launch reached the recorder, which reported that the simulator has no microphone.
- **Not done:** nothing here has run on a device. Recording from the microphone, recording with the screen locked or the app in the background, starting and stopping from the Action button, the Lock Screen control, Control Center or Siri, the Live Activity, stereo capture from the built-in microphones, interruptions by a call, location, the camera, the photo composer, dictation (including its first-use permission prompts and what the recognizer does after a pause), the share sheet and the Keychain on a real phone are unproven. So are the Home Screen quick actions on a phone, and `OpenCaptureIntent` from Siri, Shortcuts, Spotlight and its three controls, which have never run anywhere. A meal has never travelled from a phone to the meal log. A background upload has never been carried by iOS: a delivery to the edge, completion while suspended, relaunch after a system kill, `earliestBeginDate` backoff and the share extension's own session are unproven. Receiving a recording from a Watch has never run (WatchConnectivity file transfer needs a paired Watch and phone). `build-testflight.sh` has archived, signed and uploaded one build to App Store Connect (2026-12-09); installing that build from TestFlight is unproven.

## Versioning

The user-facing version is `MAJOR.MINOR.ITERATION`, stored in `MARKETING_VERSION` in `project.yml` and shared by the iOS app, its extensions and the embedded Watch targets. The baseline is `0.2.8`; this starts the iteration counter, not a reconstruction of past uploads. Set the third component explicitly for each subsequent shipped app iteration (`0.2.9`, `0.2.10`, and so on); it is not derived from commit count. A major or minor change resets the iteration to zero unless an explicit version is supplied.

`CURRENT_PROJECT_VERSION` is a separate upload identifier: `build-testflight.sh` assigns the UTC timestamp to satisfy TestFlight's build ordering. Rebuilding or retrying an upload does not itself change the user-facing version. Previously uploaded builds keep their original version; the baseline takes effect with the next upload.

## Layout

- `Sources/HumanwareShared`: used by the app and the share extension. Everything the instance supplies is read here, from Info.plist. Also the photo marks, the reading of a photo's own time, and the text of a dictated note.
- `Sources/HumanwareApp`: three screens (Capture, Today, Threads), the photo composer and its dictation, device enrollment, `CaptureCenter` (one per app process, created at launch), the recording intents (`StartCaptureIntent`, which the Action button, Control Center, the Lock Screen, Siri and Shortcuts all run, and `StopCaptureIntent`), `CaptureAction` and `OpenCaptureIntent`, which open the app straight into one capture, the recording Live Activity, and `WatchReceiver`, which receives the Watch's recordings.
- `ShareExtension`: the share sheet for links, photos, PDFs and text.
- `Widgets`: the capture control, the three controls that open the app, and the recording Live Activity.
- `App`: the app's entry point, its delegate (background upload events) and scene delegate (Home Screen quick actions), Info.plist and asset catalog.
- `Config`: build settings. `Instance.xcconfig` is the instance's and is not in source control.
- `Package.swift`: lets the first three folders build on macOS as a check. The app itself is built from `project.yml`, which also defines the Watch app and complication from `../watch`.

## Enroll a device

Each device has its own Cloudflare Access service token, created by hand and named for the device (`iphone`, `ipad`). Open `/enroll/` on the private domain (`surfaces/domain/enroll`), enter the token's Client ID and secret, and scan the code it draws from the app's Device screen. The page draws the code in the browser and sends and stores nothing; a Content-Security-Policy forbids any other request, and it clears after 90 seconds. For a device with no camera to hand, paste the code text instead. The Apple Watch uses its iPhone's credential. A code is accepted only for the build's own capture host, and the app keeps it in the Keychain, on that device only. Removing it in the app forgets it locally; revoking it is deleting the token in Cloudflare.

## How a capture travels

A voice note is saved on the phone from its first second. A tap on Record shows "starting" at once; "recording" appears only when audio is being saved, as a red button with a moving ring and a clock in tenths of a second, so the owner knows from the first frame that it is safe to speak. Before the screen shows "recording", a manifest with the capture's identity (time, device, build, context) is committed in `recordings/` in the App Group container; the audio is then written beside it as it arrives, as PCM in a CAF file that is valid at every moment and flushed to storage about once a second. The directory is excluded from device backups and stays writable while the phone is locked. Locking the phone or leaving the app does not stop recording. A call, another app taking the microphone, a microphone change, low storage, or a failed write ends the recording as interrupted, keeping everything up to that point; it never resumes silently. If the app is killed, the next launch recovers the recording as interrupted at its real duration.

Stop means saved on this device. After that, the recording is encoded once to the file that is sent (stereo AAC, 44.1 kHz, 114 kbps, about 52 MB an hour) and the queue adopts that file by hard link; the same bytes go on every retry. Encoding runs under a background task when the app leaves the screen; if iOS suspends or ends the app before a long note is encoded, the next launch, including a background launch for an upload, a Watch transfer or an intent, starts the encode again from the saved audio, and the partial file is discarded. The place, looked up once recording has started and never waited for, rides along if it arrived in time.

A recording made on the Watch arrives by WatchConnectivity, is checked against the digest the Watch sent, and joins the queue with the Watch's identity and time; only then does the phone tell the Watch it has it, and later that it was sent (see the Watch README).

Every capture, from any entry point, is in the queue in the App Group container before anything is sent. Delivery is a background `URLSession`: for each item the queue writes the multipart body to a file in its own `uploads/` directory (never the temporary directory), hands it to the system as an upload task, and records which task carries it. iOS performs the upload in its own process, so it continues while the app is suspended and completes after the app is terminated by the system; iOS then relaunches the app in the background, which records the answer and starts the next item. Up to four items travel at once, oldest first, so a long recording does not hold back a note behind it. A retry sends the identical request, and capture intake recognizes it by its capture id, so nothing arrives twice. An item is in at most one upload at a time across the app and the share extension (each has its own session); at launch the queue keeps items whose task iOS still holds, sends again those it dropped (force-quitting the app cancels its uploads), and cancels any task it has no record of. A transient failure is retried on the same session after a growing backoff (2 seconds up to 15 minutes) that iOS observes with the app suspended; bringing the app forward, Retry and enrollment send at once. A capture the service refuses is shown with the reason, can be retried, and no longer blocks the rest. With no credential on the device, or after the edge refuses it, captures wait, nothing is lost, and nothing more is sent until the app is opened. The device keeps a backup, not a library: an original stays until the service confirms it and for 30 days after, then is removed. Nothing unconfirmed is ever removed automatically; deleting one takes an explicit, warned choice on the Capture screen, which lists recordings with play and retry.

When a recording that came from the Watch is confirmed, on screen or in the background, the phone tells the Watch, which shows it as Sent.

## Photos, meals and the journal

A photo, taken with Camera or Meal or chosen with Photo, stops at the composer before it is sent. There the owner sets what it is for (Meal, Journal, or Other), checks when it was taken, and adds a note by typing or by Dictate. Send queues one capture: the photo as JPEG, the note, the mark as the capture's `context`, and the time shown as `capturedAt`. Cancel sends nothing and puts the note back in the Capture screen's field; the composer does not close by a swipe, because a photo just taken exists nowhere else.

- **Time.** A photo from the library is timed from its own EXIF date and UTC offset, so a meal sent in the evening is logged when it was eaten; a photo with no date (a screenshot, a saved image) and one just taken are timed now. The owner can move the time back, never forward.
- **Mark.** Meal opens the camera with the mark already set; Photo and Camera start as Other, which sends to the selected inbox as before. A mark replaces the selected context: capture intake knows `meal` and `journal` and tells the agent's turn what each means ([services/voice-intake](../../services/voice-intake/README.md)). For a meal the agent estimates calories, macros and nutrition from the photo and the note, adds it to the meal log ([ops/meals](../../ops/meals/README.md)), and answers in the capture's thread, where a reply corrects it. The app holds no nutrition logic and shows no log.
- **Note by voice.** Dictate turns speech into the note's text with the system recognizer, required to run on the device (`requiresOnDeviceRecognition`): no audio is kept or sent, and where the device cannot recognize its language locally the button is absent and the keyboard's dictation remains. The text stays editable. On-device recognition restarts its transcript after a pause and gives no sign that it did; `DictatedText` keeps what came before by judging from the text and its timing, which can be wrong, so the words are on screen as they arrive. Typing waits while Dictate is listening. Dictate is disabled while a voice note is recording, which holds the microphone, and stops if one starts or the app leaves the screen. A spoken note that should be kept as audio is a recording, not this.

## Recording without opening the app

The Action button, the Lock Screen and Control Center control, Siri and Shortcuts run `StartCaptureIntent`. It is an `AudioRecordingIntent` and a `LiveActivityIntent`: iOS launches the app's process without opening the app, the recording goes through the same `VoiceRecorder` and `RecordingStore` as the app's button, and a Live Activity on the Lock Screen and in the Dynamic Island shows the elapsed time and Stop (`StopCaptureIntent`). Opening the app during such a recording shows the same recording and its elapsed time, because one `CaptureCenter` exists per process from launch. What Apple documents, and what that leaves for the device:

- An `AudioRecordingIntent` must start a Live Activity when recording begins and keep it while recording; without one the recording stops ([AudioRecordingIntent](https://developer.apple.com/documentation/appintents/audiorecordingintent)). The app starts it right after the recorder commits the recording, for every start.
- A `LiveActivityIntent` is performed in the app's process, which the system launches without opening the app, and may start a Live Activity from the background, which an app otherwise cannot ([LiveActivityIntent](https://developer.apple.com/documentation/appintents/liveactivityintent), [Activity.request](https://developer.apple.com/documentation/activitykit/activity/request(attributes:content:pushtype:)), [Adding interactivity to widgets and Live Activities](https://developer.apple.com/documentation/widgetkit/adding-interactivity-to-widgets-and-live-activities)). That is why the control and the Stop button work without the app's code in the widget extension.
- An intent runs on a locked device unless it asks for authentication ([authenticationPolicy](https://developer.apple.com/documentation/appintents/appintent/authenticationpolicy)). Apple also writes that buttons in widgets and Live Activities are inactive on a locked device until the person authenticates ([same article](https://developer.apple.com/documentation/widgetkit/adding-interactivity-to-widgets-and-live-activities)); whether Stop on the Lock Screen asks for Face ID is for the device check. The Action button and Siri can stop it too.
- Before the first unlock after a restart, files with `completeUntilFirstUserAuthentication` protection cannot be read or written ([FileProtectionType](https://developer.apple.com/documentation/foundation/fileprotectiontype/completeuntilfirstuserauthentication)). The recorder writes and removes a small file before it touches the microphone; if that fails the intent ends with "storage is locked … unlock it once", and no recording indicator appears. Whether iOS runs the intent at all before the first unlock is unknown.
- If Live Activities are turned off for the app, recording still starts and iOS may stop it; it then ends as interrupted, saved up to that point.

No "open the app" fallback remains on the iPhone.

## Opening straight into a capture

A long press on the app's icon offers four quick actions, in this order: Take Photo, Voice Note, Log Meal, Quick Note. Each opens the app on the Capture screen already doing that: the camera, a recording, the camera with the Meal mark set, or the note field with the keyboard up. They are `CaptureAction`'s four cases, registered at every launch as the app's dynamic shortcut items, so iOS shows none until the app has been opened once after it is installed.

iOS delivers a quick action to a scene delegate, which hands it to `CaptureCenter`; `RootView` takes it from there, switches to Capture, and passes it to the Capture screen. At a cold launch the request waits in `CaptureCenter` until the screen exists. A photo already in the composer, or a camera already open, is left alone: the app comes forward on it. With the Device sheet open, the action runs once the sheet has closed.

`OpenCaptureIntent` does the same from outside the Home Screen: Siri and Shortcuts ("Log Meal with …"), Spotlight, and three controls for Control Center, the Lock Screen and the Action button (Take Photo, Log Meal, Quick Note). It always opens the app, because a camera or a keyboard needs the screen. A voice note that should not open the app is still `StartCaptureIntent` and the Capture control. Apple documents an `OpenIntent` as the way a control opens its app, and requires the intent in both the app and the widget extension ([Creating controls to perform actions across the system](https://developer.apple.com/documentation/widgetkit/creating-controls-to-perform-actions-across-the-system)), which is why it lives in `CaptureIntents.swift`.

What the device check has to settle: iOS keeps a scene's configuration between launches, so on a phone that already had the app, whether the first quick action after an update reaches the new scene delegate is unknown; closing the app from the app switcher gives it a new scene.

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

`build-testflight.sh` generates the project, archives the app with its Watch app, and uploads to TestFlight internal testing with an App Store Connect API key taken from the environment. The key is a team key with the Admin role.

### First upload

With an API key, Xcode's automatic signing created the certificates and profiles but could not attach an App Group to an identifier: it reported "Authentication failed" for the share extension until the group was attached in the developer portal. Whether it can register the identifiers themselves is unproven; they were registered for it. Once per team, before the first upload:

1. Register the App Group `group.<bundle id>`.
2. Register five explicit App IDs: `<bundle id>`, `<bundle id>.share`, `<bundle id>.widgets`, `<bundle id>.watchkitapp` and `<bundle id>.watchkitapp.widgets`. The last four can be created through the App Store Connect API (`POST /v1/bundleIds`).
3. Enable App Groups on `<bundle id>` and `<bundle id>.share`, and attach the group to each in the developer portal. The API can enable the capability but has no call that attaches a group.
4. Create the App Store Connect app record for `<bundle id>`, platform iOS. The Watch app needs none.
5. Create an internal TestFlight group with access to all builds and add the testers.

Apple's registry refuses any App ID ending in `.watchkitapp.complication`, which is why the complication's identifier ends in `.widgets`. The app icons are not in source control; the build script generates the iPhone and Watch icons from the instance's source image, so a simulator build shows the missing-icon warnings.

## Device checklist

The owner's check before replacing the live flow, on a physical iPhone and paired Watch, each confirmed in the inbox. Nothing above counts as proven until these pass.

1. **Lock Screen recording.** With the phone locked, press the Action button (assigned to Capture), speak, lock the phone again, stop from the Lock Screen Live Activity, leave the phone locked, and confirm the note arrives. Note whether Stop asked for Face ID.
2. **Watch with the phone in a pocket.** Record on the Watch with the phone in a pocket, never open either app, and confirm the note arrives and the Watch shows Sent.
3. **Lock in the middle.** Start in the app, lock the phone mid-sentence, keep speaking, unlock: the same recording runs with the right elapsed time; Stop, and confirm one note with every part of the sentence.
4. **Relaunch.** Record a long note, lock the phone, and confirm it arrives without opening the app again. Then, with the phone offline, record a note, force-quit the app, go online, open the app, and confirm it arrives once.
5. **Meal.** Tap Meal, photograph a plate, dictate a few words with a pause in the middle, and Send; then choose a photo of an earlier meal from the library and confirm the composer shows the time it was taken. Confirm each arrives as its own thread marked Meal with an estimate and the day's total, and that a correction in the thread changes the logged entry.
6. **Quick actions.** Close the app from the app switcher, long-press its icon, and choose Log Meal: the camera opens with Meal set. Then, with the app open on Threads, go to the Home Screen and choose Quick Note: the note field is ready with the keyboard up. Try Take Photo and Voice Note the same way, and one of the new controls from Control Center.
7. **Start feedback.** Tap Record in the app and watch the button: it changes on the tap, and once it is red the ring and the clock move at once, with no still second. Say a word the instant it turns red and confirm the note has it. Then start from the Action button and note how long the Live Activity takes to appear and whether its clock sits at zero.
