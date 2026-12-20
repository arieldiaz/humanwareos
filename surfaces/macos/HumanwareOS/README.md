# HumanwareOS menu bar app

A menu bar accessory for capture, tags, automatic time tracking and the open-thread list. Build it with `build-app.sh` (`debug` or `release`, then the icon source PNG, the instance's one icon picture; `macos-icon.swift` shapes it into the macOS rounded square, and a `release` build without one fails, while a `debug` build without one uses the default `AppIcon-source.png` kept here; ad-hoc signed unless the release helper supplies a Developer ID identity; [App icon](../../ios/README.md#app-icon)). A release is `release-update.sh <version> <build> <icon source PNG>`, test it with `surfaces/shared/swift-test.sh surfaces/macos/HumanwareOS`.

## Capture

⌥Space opens the capture panel, which lists the keys that work at that moment under the field. ⏎ sends the text as a note; ⌥Space again, with the field empty, the microphone, Record Audio Note in the menu, or an optional shortcut starts an audio note at once. While recording, ⏎ (the red Stop ⏎ button), Esc or ⌥Space stops and sends it, and the panel leaves. Both are clients of capture intake ([docs/voice-channel.md](docs/voice-channel.md)) through [HumanwareKit](surfaces/shared/HumanwareKit), exactly as the iPhone is: each capture is saved first in `~/Library/Application Support/HumanwareOS/Capture` and delivered from there by a background upload session, so a note typed offline is sent when the Mac is back. An original stays until the service confirms it and for 30 days after. Whatever is not sent (not enrolled, refused, still waiting) is said in the panel, and a waiting capture retries on its own.

## Enroll this Mac

The Mac has its own Cloudflare Access service token, created by hand and named for it (`mac`). Open `/enroll/` on the private domain, enter the token's Client ID and secret, copy the code text, and paste it in Settings. The Mac build is generic, so it sends to the capture host the code names and shows that host in Settings; the code is kept in the login keychain on this Mac only. Removing it in Settings forgets it locally; revoking it is deleting the token in Cloudflare.

## Settings

The app shows its name as Helm (`CFBundleDisplayName`), while the bundle stays `HumanwareOS.app` with executable `HumanwareOS` and identifier `com.humanwareos.menubar`: Sparkle installs an update over the installed copy at its existing path, so a new file name would not reach an installed Mac, and a new identifier would be a different app to the system. The menu bar glyph is the system sailboat symbol, because the app icon is opaque.

Settings holds the enrollment and the Record Audio Note shortcut, unset until recorded; ⌥Space and ⌃⌥T are refused because the app uses them.
