# Connect: the MCP bridge for outside apps

Authenticated, stateless Streamable HTTP MCP bridge from an outside assistant app (Grok, Muse) into the HumanwareOS data plane. The framework owns the protocol and storage mechanics; an instance supplies the listen address, public HTTPS origin, launchd services, tunnel, secret references, and a list of clients. Each client is one door: its own mount path, context allowlist, data-root-relative destinations (`workRoot`, `memoryProposalRoot`, `artifactStageRoot`), and credentials. Every record a door writes carries that client's id as its source.

The bridge exposes five tools to every door:

- `get_context` reads only configured Tier 2 projections and returns bounded content.
- `record_turn` appends one exchange, the owner's words as the app gives them and the app's reply, to the conversation's session record.
- `save_work` creates an idempotent Markdown work item.
- `propose_memory` appends a proposal for later curation and never edits current memory.
- `stage_artifact` creates an inert, escaped-text artifact candidate and never promotes or publishes it.

A door with `capture: true` may submit a photo (up to 8 MiB) and/or dictated note with a capture time, context and optional location to the local voice intake queue. One client may add 30 captures an hour; the next is refused and stores nothing. Retry with identical content and timestamp; the capture ID is the receipt. The intake service must run on the same data root. A capture is posted to the intake channel and starts no agent turn ([Connector captures](services/voice-intake/README.md)). A capture with `context: meal` may also carry `meal`, the app's own estimate (`title`, `confidence`, optional `kind` and `assumptions`, and 1 to 40 `items` with `kcal`, `proteinG`, `carbsG`, `fatG` and the optional nutrients of the [meal log](../../ops/meals/README.md)); unknown fields, wrong types and out-of-range numbers are refused before anything is saved. After the capture is accepted under the hourly cap, the bridge calls `ops/health/health.py add` once for it: a `food` event whose `source` is the door's id, `externalId` the capture ID, and `payload.model` `<label> (reported)`, so it is the app's report and the meal commands read it with the owner's own entries. A retry reaches the writer with the same key and changes nothing. If the writer refuses after the capture is saved, the error names the capture ID and a retry logs the meal once. Without `meal` the capture logs nothing.

A door whose config has `healthLog: {"source": "<label>"}` also gets one more tool, and no other door lists or accepts it:

- `log_health_event` appends one event (`domain`, `type`, `occurredAt`, `payload`, optional `privacy` and `note`) to the [health event log](../../ops/health/README.md). It is write-only: the answer is the entry's `id` and a `status` of `created`, `exists` or `revised`, and no tool, resource or path lets a door read events, day totals or the index. The bridge stamps `source` from the config and uses `operationId` as the entry's `externalId`, so a retry is a no-op that names the existing entry. A caller corrects an entry it logged by sending the corrected event with `supersedes` set to the returned id (`revise --source` refuses any other source's entry as missing; repeating a correction restates the same values). The only writer is `ops/health/health.py`, found through `HUMANWARE_RUNTIME_ROOT` when it is set, so a bridge that outlives its build still writes; it runs with the data root and the process's `HUMANWARE_TIME_ZONE`; its one-line refusals come back as tool errors.

## Conversations are sessions

Every write names a `conversationId`, and every write for one conversation lands in one session folder, `evidence/sessions/<yyyy>/<mm>/<client id>-<first 16 hex of sha256(conversationId)>/`, filed under the UTC month of the conversation's first write and found by name in any later month. It follows the [session records](ops/session-records/README.md) layout, so the daily journal and the root agent read it like any other session:

- `session.json`: `schema`, `id` (`<client id>:<hash>`), `origin: "connect"`, `source` (the client id, which names the app), `conversationId`, `startedAt`, and `updatedAt`, the last write's time, replaced atomically on each new write.
- `transcript.jsonl`: append-only, in session records' normalized line shape. `record_turn` appends a `user` and an `assistant` line, except that an app with a `keyEnv` gets role `reportedUser` for the first and `reportedBy` in its `turns/` record, because a static key proves the app and not that the owner said it; `save_work`, `propose_memory` and `stage_artifact` each append one `toolResult` line naming the tool, the title or subject, and the returned `data:` location, so the file tells the whole conversation.
- `turns/<key>.json`: the write-once record of each `record_turn`. Work, proposals and staged artifacts keep their own files under the door's roots.

`pending.mjs` lists the conversations the root agent has not read yet. It is plain code and read-only:

```text
node pending.mjs --data-root <dir> [--since <ISO time>] [--quiet-seconds <n>]
```

It prints `{"pending": [{session, source, startedAt, updatedAt, lines}], "newest": <updatedAt or null>}` for the connect sessions whose `updatedAt` is after `--since` and at least `--quiet-seconds` old. A caller passes `newest` as the next `--since`.

Every write requires a caller-supplied `operationId`. Retrying the same input is a replay, which adds no transcript line unless a crash left the operation's file without its line, and then adds it once; reusing an operation ID with different input fails. Returned locations are logical `data:` references rather than host paths.

The service binds only to loopback. Put a named HTTPS tunnel in front of it and expose only the configured MCP mounts, OAuth endpoints, and standards-based OAuth metadata.

A client declares `oauth`, `keyEnv`, or both. With `oauth`, the bridge supports authorization code with mandatory PKCE S256, a public client, bounded redirect hosts, one-time five-minute codes, one-hour signed access tokens, and 180-day refresh tokens; the owner approves a connection with a separate high-entropy password. With `keyEnv`, the door accepts the bearer key of at least 32 characters held in that environment variable, for an app that stores an API key instead of signing in; a single `tools/call` POST needs no handshake but must send `Accept: application/json, text/event-stream`. Its JSON-RPC batches hold at most 10 messages; a larger one is refused whole. A token or key opens only the door it was issued for. A door whose key is absent stays shut to key access while the other doors serve, and loopback `/health` reports which credentials each door has. The signing key of at least 32 characters also opens every door for private operational acceptance. Neither request bodies nor credentials are logged.

Run its tests with:

```text
npm ci --ignore-scripts
npm test
```
