# HumanwareOS menu bar app

A menu bar accessory for capture, tags, automatic time tracking and the open-thread list. Build it with `build-app.sh` (`debug` or `release`, then an optional icon source PNG with the macOS icon shape, a rounded square on a transparent 1,024-pixel canvas, which replaces the `AppIcon.icns` kept here; ad-hoc signed unless the release helper supplies a Developer ID identity), test it with `surfaces/shared/swift-test.sh surfaces/macos/HumanwareOS`.

## Capture

⌥Space opens the capture panel, which lists the keys that work at that moment under the field. ⏎ sends the text as a note; ⌥Space again, with the field empty, the microphone, Record Audio Note in the menu, or an optional shortcut starts an audio note at once. While recording, ⏎ (the red Stop ⏎ button), Esc or ⌥Space stops and sends it, and the panel leaves. Both are clients of capture intake ([docs/voice-channel.md](docs/voice-channel.md)) through [HumanwareKit](surfaces/shared/HumanwareKit), exactly as the iPhone is: each capture is saved first in `~/Library/Application Support/HumanwareOS/Capture` and delivered from there by a background upload session, so a note typed offline is sent when the Mac is back. An original stays until the service confirms it and for 30 days after. Whatever is not sent (not paired, refused, still waiting) is said in the panel, and a waiting capture retries on its own.

## Pair this Mac

On this Mac, open the Devices page on the private domain (`/voice-intake/devices/` in the reference instance) and click Add this Mac. The page opens Helm with `humanwareos-mac://pair?url=…&capture=…&ticket=…`. Helm refuses an address that is not `https` or whose host, as written, has anything but ASCII letters, digits, dots and hyphens; otherwise it asks before it does anything, naming the private domain's host and the host this Mac's captures will go to, with Cancel as the default and Pair disabled for the first second. On Pair it makes this Mac's key in the Secure Enclave (a software key on a Mac without one), registers the public half with the one-time ticket, refuses an answer naming any other capture address, and from then on signs every upload; the key stays in the login keychain on this Mac only. The private domain posts a notice of every pairing to Slack before it completes; if it cannot, it undoes the pairing and Helm says "Pairing could not be confirmed, try again". Any web page can open that address, so a pairing link the owner did not just ask for is declined in that alert, and while one alert is open other links are ignored. Unpair in Settings deletes the key here; Revoke on the Devices page refuses the Mac's next capture. The protocol is "Paired devices" in [services/voice-intake/README.md](services/voice-intake/README.md).

A Secure Enclave key made through CryptoKit needs no entitlement, so the Developer ID and ad-hoc builds both use it: on an Apple silicon Mac an ad-hoc signed and an unsigned binary each created, used and reloaded one, and the kit's queue signed a real loopback upload with one.

## Settings

The app shows its name as Helm (`CFBundleDisplayName`), while the bundle stays `HumanwareOS.app` with executable `HumanwareOS` and identifier `com.humanwareos.menubar`: Sparkle installs an update over the installed copy at its existing path, so a new file name would not reach an installed Mac, and a new identifier would be a different app to the system. The menu bar glyph is the system sailboat symbol, because the app icon is opaque.

Settings holds the pairing state (paired as a name with a host, with Unpair, or how to pair) and the Record Audio Note shortcut, unset until recorded; ⌥Space and ⌃⌥T are refused because the app uses them.
