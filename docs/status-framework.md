# Status framework

Run lifecycle and workflow status are separate facts. The host records run lifecycle and derives a bot-owned Slack root status from it; a human status on the root always wins.

Budget: 900 words. Over it, consolidate.

## Run lifecycle

- `working`: admitted execution owns the next move.
- `act`: the run ended and the turn returns to the human.
- `closed`: the owner asked to close the thread.

`done` is not a current alias. Historical append-only records are not rewritten. Domain processing states and harness completion are separate vocabularies.

The first model-start event admits a run as `working`; duplicate starts are idempotent, and the end of the latest admitted run records `act`. At gateway startup, a thread whose newest recent record is still `working` is recorded `act` as a recovery.

When the owner asks to close, the agent finishes the other requested work, then calls `close_thread` with a human summary, a technical summary, and follow-ups. The host records `closed`, then seals the session record: captures it, exports the Slack thread, writes the close report (that summary, then ledger tokens and cost priced like the console) and the technical summary, appends the ledger completion event, posts the report, and queues the `closed` root status and the Notion entry the projector writes from the sealed record. Each step is idempotent and recorded in `close.json`; a failed step does not stop independent ones, the post names it, and `close_thread` with `retry` runs only what is missing. Every run end also captures the record in the background, without a timer. Closure is soft: later sends, completions, scheduled wakes, and human messages proceed normally.

## Slack root status

The canonical root statuses:

- `working`: 🔄 (`arrows_counterclockwise`)
- `act`: ✋ (`raised_hand`; normalize Slack's read alias `hand`)
- `scheduled`: 🗓️ (`calendar`)
- `closed`: ✅ (`white_check_mark`)
- `unknown`: no accepted canonical reaction

**Bot-owned.** After its ledger write, each lifecycle record queues the status that follows from it: `working`; at `act`, `scheduled` when an enabled scheduled job with a future run targets the thread, otherwise `act`; `closed` with the seal. A job added, changed, or removed moves a root between `act` and `scheduled` through a command applied only while the bot holds the status it names. A status the owner requests through the status tool holds until the thread's next run. Work a run delegated does not hold `working`.

The projector is the only writer of status reactions. It applies the newest queued command per root, drops one for a root that carries a human status, and expires one older than seven days. Acknowledgement, typing, work-thread creation, and generic reaction tools never write a canonical status emoji; per-message provenance reactions are unaffected.

**Human.** An instance-configured human status actor is authoritative. The system never removes or rewrites human reactions; the human changes status by swapping the canonical reaction. A human canonical add or remove clears the bot-owned status on that root. Other people's reactions and noncanonical emoji do not set status.

Status is derived from the current root snapshot. Exactly one human canonical reaction is that status; more than one is ambiguous, projects as `unknown`, and is journaled for manual review. With none, the single status held by configured bots applies, and zero means `unknown`. Never resolve ambiguity by reaction order, precedence, or inference.

## Projection and recovery

Slack is the source for workflow status. During an explicitly configured migration, a Status edit on an unclaimed baseline row may replace or clear only configured bots' canonical reaction on that root; it cannot affect new or human-claimed roots, human reactions, or any other Notion property.

The Slack adapter consumes structured `reaction_added` and `reaction_removed` events for message items. It accepts only configured human actors and canonical status reactions, silently claims the event before ordinary agent dispatch, and never wakes a model or posts a reply. Prose rendering of a system event is not an authentication or parsing boundary.

A status command or, after a short debounce, a human event makes the projector refetch the exact message, verify it is a root, and upsert the row by `channel_id:thread_ts` without scanning other roots.

Processing is idempotent. Deduplicate Slack retries by event ID and, when multiple apps observe one workspace action, by a stable logical event key. A status-change timestamp never moves backward. A validated event supplies its timestamp; reconciliation without one uses observation time and records that provenance.

A full reconciliation runs when the projector's job loads with nothing queued and, after a command, once the last one has aged past its interval; never on a timer. It applies queued commands between rows and repairs dropped, delayed, duplicated, or out-of-order events and Notion write failures.

## Verification and release

Verify that each lifecycle record queues one status command and nothing else writes a root reaction; a wake pending at run end projects `scheduled`; an owner-requested status survives it; startup recovers an interrupted run; closure records lifecycle, posts one report, and queues the closed status; a human status blocks bot commands and a conditional command needs the status it names; status reduction covers every holder and count case and `hand`; events converge after retries and reordering without waking a model; and Notion preserves page bodies, comments, and unrelated properties. Live acceptance has a run move a root through each bot status and the configured human add, change, and remove each status while Notion follows. Merge and production activation require separate human approval.
