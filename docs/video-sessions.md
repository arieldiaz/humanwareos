# Video sessions

A video session is one sitting on a tripod: one or more takes, each a single movie file, with an optional label and note the owner adds afterwards. A paired device sends it over the private network to [capture intake](docs/voice-channel.md). The mini verifies and files the originals, makes a time lapse, and posts one inbox thread. Nothing here uses the capture listener, the edge tunnel, or the photo library.

Budget: 700 words.

## Wire

Authentication is the paired-device signature of [capture intake](services/voice-intake/README.md) over the path the device sent; there is no new credential. Only the originals listener answers these routes; the tunnel's capture listener answers 404. The base address is the pairing's capture address with `capture` replaced by `video`. `sessionId` is 32 lowercase hex characters made by the device; takes number 1 to 99.

- `PUT <base>/<sessionId>/takes/<n>`: the movie's bytes, with their SHA-256 in the digest header. `201 stored`. `200 duplicate` when that take is stored with the same digest, answered from the headers alone. `409 take_conflict` for a different digest. `413` over `maxTakeBytes`. `415` unless the bytes are a QuickTime or MP4 movie. `400 body_mismatch`. `507` when the volume would fall under `minFreeBytes`. `429 busy`. `408` after the idle limit. The body is hashed as it streams to a spool file. No whole-request limit applies, since a movie may take hours; the idle limit is the guard.
- `PUT <base>/<sessionId>`: the manifest, JSON of at most 256 KiB with schema `humanware.video-session/1`, signed the same way. It may precede or follow the takes; a later one replaces an earlier one until the session is complete. `202` lists `missingTakes`. `200 complete` means every listed take is stored with its listed size and digest; the same manifest again answers the same. `409 session_complete` answers a different one; `409 take_mismatch` names stored takes that differ. Device name and model come from the pairing, never the manifest.
- `GET /video/<sessionId>/`, `timelapse.mp4`, `poster.jpg` and `take/<n>`: the session page and its media, with byte ranges, unsigned, behind the private domain's boundary like recordings. The page has no script.

## What the mini keeps and derives

- **Originals** are Tier 0 at `<evidenceRoot>/YYYY/MM/<sessionId>/take-<n>.mov` beside `session.json`, create-only, mode `0600`, never sent to any model. The month is the session's start in the instance time zone, known only from the manifest, so a take waits in a staging folder until the session completes.
- **Derived** files are replaceable: `<derivedRoot>/<sessionId>/timelapse.mp4` and `poster.jpg`. The time lapse joins every take in order, without sound, with the long side 1280 pixels, 30 a second, about a minute long and never less than eight times faster than the take.
- **Deriving** runs outside the serial capture worker, so a long encode never delays a voice note. It is idempotent and retried within a bound, then held; a held session fails health, as a held capture does.
- **Limits** live under `video` in the service config: `maxTakeBytes` (32 GiB), `minFreeBytes` (20 GiB), and `warnBytes` (100 GiB of stored sessions), at which one notice goes to the notice channel. Nothing is deleted automatically.

## The thread

When the time lapse exists, the session becomes one capture row that the ordinary worker posts. The root is `Tennis · 1 h 2 min`, or `Video session · 1 h 2 min` without a label. The first reply has the device glyph and place label, the note, a link to the session page, the size and take count, a line for each gap between takes, then the closing rule. Coordinates never reach Slack. A session with a note admits one agent turn, as a photo with a note does; its request record says the footage was not supplied and must not be sent to any model or service. A session without a note admits none.

## What the instance supplies

The private route for `/video/`, the `video` config (roots, limits, encoder), the time zone, the notice channel, and ffmpeg and ffprobe.

## Not proven

Tests use made-up movies and fake Slack and gateway. They do not prove a phone sending a real session, the private route carrying a multi-gigabyte upload, the hardware encoder on a multi-hour take, or a nearly full volume.
