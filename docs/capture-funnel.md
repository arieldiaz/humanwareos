# Capture funnel

One path from a capture to something kept or shared, in four steps: capture, keep, derive, share. The owner's effort belongs only at the ends: the capture, and a short taste pass before sharing.

Budget: 1,000 words. Over it, consolidate.

## Capture

Every input has one automatic route, and no route asks the owner to file anything.

- **Voice** arrives through capture intake, owned by [voice-channel.md](docs/voice-channel.md).
- **Conversations** arrive as session records, owned by [data-plane.md](docs/data-plane.md).
- **Phone photos** arrive through the media library's phone app, backing up in the background. A wearable camera that syncs to the phone rides it. A recorded video session arrives through capture intake ([video-sessions.md](docs/video-sessions.md)) and is imported to the library when the instance has one.
- **Camera cards** arrive through an import that starts when the card mounts, only reads it, verifies each copy by checksum, and never erases or formats.

A new input gets a route into one of the two stores below.

## Keep

Words live in the data plane's evidence. Photos and video live in one **media library** chosen by the instance, the system of record for that class of evidence, under the stream's rules:

- An original is kept byte for byte. Edits are stored beside it, never over it.
- Only the owner deletes. The agent's key can add, organize, and create or revoke share links; it cannot delete a photo or an album.
- The library is never exposed to the internet.
- Its storage has its own backup, outside the daily data-root mirror. No card is erased until that backup has passed a restore.

[`ops/photos/`](ops/photos/) is the agent's only route in. Importing the same files twice adds nothing.

## Derive

Derived items are replaceable and name their sources.

**Journal.** One entry per local day that has inputs, at `generated/journal/<yyyy>/<yyyy-mm-dd>.md`, and one per ISO week (`<yyyy>-W<nn>.md`) written only from that week's daily entries. [`ops/journal/`](ops/journal/) gathers the day into one bundle: the owner's captures, the owner's turns and the delivered replies in that day's conversations, the meal log, and what the library holds for the day. An agent writes the entry from the bundle alone. The tool, not the model, stamps it with its sources, the bundle's hash, the model, and every unavailable input. The entry keeps the owner's ideas in the owner's terms, separates what was thought, done, decided, and left open, and labels anything it could not verify. A rewritten entry keeps the earlier one beside it. An entry is Tier 1: read on the private domain as an artifact, one per day or week, and never sent to a channel in full. Memory promotion stays a separate deliberate step.

**Session summary.** A closed session's `summary.md` states what was asked, decided, produced, and left open, above the usage figures. [`ops/session-records/`](ops/session-records/) owns the file.

**Albums.** A shoot, a trip, or a day becomes an album when the owner asks or names a rule.

**Cuts.** Video is cut in two passes. The agent makes proxies, a transcript with word timings, and shot boundaries, builds an edit decision list (each clip, its in and out points, the reason, the target shape), and renders a quick captioned preview from the proxies. The owner reviews the preview, never the list. The final render uses the list behind the accepted preview and is cut from the originals. Captions come from the word timings. Music comes only from a library whose license has been read. A public piece starts from an idea the owner wants to express; the footage supports it.

## Share

A share is one link per album, served by a proxy that can reach only what has been shared. Nothing publishes by default.

- **The owner names the album.** An agent creates a link only when asked for that album and reports the link and item count. Revoking is one command.
- **Downloads are on by default,** at full quality, with one button for the whole album.
- **Location stays private.** A download carries no position unless the owner chose that for the album. A file without a position is served as it is; a located photo is served as a full-quality copy with the position removed. Until an instance can make that copy, a downloadable share of located photos is refused.
- **Shared albums are unlisted.** The proxy asks crawlers not to index, has no home page, and lists nothing.
- **The gallery shows no metadata** unless the instance turns a field on. Guest upload is off; expiry and a password are per link.
- **A journal entry is private.** Publishing part of one goes through the artifact service like any other artifact.

## What a release proves

1. A phone photo reaches the library within a day without the owner opening an app.
2. A card import ends with every file verified and the card unchanged; a second import adds nothing.
3. The agent's key is refused when it tries to delete.
4. From outside the private network, a share link loads and is marked not to be indexed, and the library does not load.
5. "Download all" returns full-quality files, byte-identical for originals that carry no position.
6. A located photo downloads without its position, or the share is refused, unless the owner chose otherwise for that album.
7. A journal entry lists every source and each unavailable input.
8. A restore of the library's backup opens in a fresh library with the same items.
9. A final render is cut from originals with the edit list behind the preview the owner accepted.

## Open

A session transcript does not mark who authored a turn, so the journal gatherer recognizes system-written turns by how they open. Once session records store the author, that list is deleted.

## Instance choices

The instance names the library and proxy with their versions, the private and public origins, the secret names, each device's route, the day's time zone, where entries are read, and the stages with their pass tests.
