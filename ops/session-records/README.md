# Session records

Gives every session one folder in the data root holding its full record, so no conversation lives only in a tool's storage. [docs/data-plane.md](docs/data-plane.md) owns the rule; this is the writer.

## Folder

`evidence/sessions/<yyyy>/<mm>/<session-id>/`, from the ledger's logical session (`slack-<channel>-<thread>`, `openclaw-<agent>-<window>`, or `<tool>-<id>` for a direct Claude Code, Codex or Cursor session) and its UTC start month.

- `session.json`: ids, agents, models, harnesses, status, and every copied source with origin, size, SHA-256, copy time and verification.
- `transcript.jsonl`: normalized messages, tool calls and results; lines are only appended. A Claude CLI transcript the session owns adds its calls and results, because OpenClaw's own events hold only that harness's messages. A Cursor chat under OpenClaw has no timestamps, so its calls stay in the raw copy.
- `tools/`: byte-exact copies of the OpenClaw events and archives and the CLI transcripts.
- `usage.json`: the session's own ledger reports by run, and `rollup`, the priced total with its `workers`, one entry per worker run.
- `summary.md`: the session console's summary until a close writes its own.
- `notes/`: the Claude Code project's notes, with `manifest.json`.
- `slack-thread.json`, `close.json`, `technical.md`: written when the thread closes. The export holds every message, and attached files are listed by metadata, not downloaded. `close.json` records each close step (`capture`, `slackThread`, `summary`, `ledger`, `post`, `notion`) with status, time and error, the Notion page id, and what the closing agent passed to `close_thread`: `summary`, `technical` and `followUps`. After a close, `summary.md` is the close report (that human summary, then the statistics) and `technical.md` is the technical summary.

Every run end starts `write` in the gateway plugin, one at a time per session. The session console build starts it once more for each session whose usage reports it has just appended, because a run's report reaches the ledger after that first capture. A folder lock keeps all writers serial. Unchanged sources are not recopied; a copy replaced by anything but its own extension is kept under a versioned name. A copy is verified when it and the source's first copied bytes hash the same.

## Attachments

`evidence/sessions/attachments/` holds every file OpenClaw staged for a channel message: a screenshot, a document, a voice note. OpenClaw's `media/inbound/` is a cache: the base config's `attachments.ttlHours` has OpenClaw remove staged media older than seven days, and it saves a thread's files again under new names on each turn. So each distinct content is copied once, named `<sha256><extension>`, and `index.jsonl` has one line per staged name: `name` (the name transcripts cite), `file`, `sha256`, `bytes`, `modifiedAt`, `capturedAt`. Every `write` captures what is new, so a file is copied within one run of arriving; `verify --all` re-checks every copy.

## Commands

```sh
session_records.py write --session <id, key or tool-id>
session_records.py backfill [--dry-run] [--since YYYY-MM-DD] [--limit N]
session_records.py seal --session <id> < steps.json
session_records.py verify <folder> | --all
session_records.py index
session_records.py attachments
session_records.py audit [--since YYYY-MM-DD]
```

`seal` is called by the gateway's close sequence, which fetches and posts Slack itself and passes this command data on stdin. Its `capture` step also returns `usage`: the session's own and its workers' ledger reports rolled up and priced by the session console's code (`Ledger.cost`: tokens by class, `amount` as API list-price equivalent, `reports`, `unavailable` for reports with no price), which the close report prints; the gateway keeps no usage reader or price table of its own. It runs or records only the steps not already ok for that close, and keeps the summaries the close first recorded, so a retry repeats them. To finish a half-closed thread, ask its lead agent to call `close_thread` with `retry`. `verify` fails a close that has a step not ok. `index` ends each line with `sealed`, `unsealed` or `open`. `audit` lists closes with no Notion page id, and threads the Notion projector's local state shows closed with no `close.json`. It makes no network call and exits 1 on any.
