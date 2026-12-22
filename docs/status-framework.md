# Status framework

Run lifecycle and workflow status are separate facts. The host records run lifecycle and derives a bot-owned Slack root status from it; a human status on the root always wins.

Budget: 1100 words. Over it, consolidate.

## Run lifecycle

- `working`: admitted execution owns the next move.
- `act`: the run ended and the turn returns to the human.
- `closed`: the owner asked to close the thread.

`done` is not a current alias. Domain processing states and harness completion are separate vocabularies.

The first model-start event admits a run as `working`; duplicate starts are idempotent. The root stays `working` until the last live run ends, which records `act`; a newer run replaces only its own agent's older one. At gateway startup, a thread whose newest recent record is still `working` is recorded `act` as a recovery.

When the owner asks to close, the agent finishes other requested work, then calls `close_thread` with a human summary, a technical summary, and follow-ups. The host records `closed`, then seals the session record: captures it, exports the Slack thread, writes the close report (that summary, then ledger tokens and cost priced like the console) and the technical summary, appends the ledger completion event, posts the report, and queues the `closed` root status and the Notion entry the projector writes from the sealed record. Each step is idempotent and recorded in `close.json`; a failed step does not stop independent ones, the post names it, and `close_thread` with `retry` runs only the missing ones. Every run end also captures the record in the background, without a timer. Closure is soft: later runs and messages proceed normally.

## Slack root status

Canonical root statuses:

- `working`: 🔄 (`arrows_counterclockwise`)
- `act`: ✋ (`raised_hand`; normalize Slack's read alias `hand`)
- `scheduled`: 🗓️ (`calendar`)
- `waiting`: 🚧 (`construction`)
- `closed`: ✅ (`white_check_mark`)
- `unknown`: no accepted canonical reaction

**Bot-owned.** After its ledger write, each lifecycle record queues its status: `working`; at `act`, `waiting` when an enabled job targeting the thread is gated on a condition (a trigger script or a watcher schedule), which outranks a fixed time because the dependency holds the thread, else `scheduled` when one has a future run, otherwise `act`. A job added, changed, or removed moves a root among those three through a command applied only while the bot holds a status it names. A status set through the status tool holds until the thread's next run: the owner's request, or `closed` when a run leaves the owner nothing to do. Work a run delegated does not hold `working`.

The projector is the only writer of status reactions; per-message provenance reactions are unaffected. It applies the newest queued command per root, drops one for a root carrying a human status, and expires one older than seven days.

**Human.** An instance-configured human status actor is authoritative. The system never removes or rewrites human reactions; the human changes status by swapping the canonical reaction. A human canonical add or remove clears that root's bot-owned status.

Status is derived from the current root snapshot. Exactly one canonical reaction from that actor is the status; more than one is ambiguous, projects as `unknown`, and is journaled for manual review. With none, the single status configured bots hold applies; zero means `unknown`. Never resolve ambiguity by reaction order, precedence, or inference.

## Thread mode

A thread has a mode beside its status: execution (⚡ `zap`, the default) or brainstorm (🧠 `brain`). Mode never counts as status, makes status ambiguous, or changes its projection.

The projector writes the bot-owned ⚡ when it first projects a status on a root. A configured human actor's `brain` or `zap` on the root wins: the system never removes or rewrites it, removes only its own mode reaction when the human's differs, and restores ⚡ when the human removes theirs. Two different human modes read as unknown.

Human mode events follow the human status path: structured reaction events from configured human actors only, journaled as `kind: mode`, never waking a model or posting a reply.

Each Slack thread turn gets one line from the root, added at `before_prompt_build`, such as "Thread mode: brainstorm (set by the human on the root post)"; without a human mode it names execution as the default. A failed Slack read adds nothing and never fails the turn.

## Projection and recovery

Slack is the source for workflow status. During an explicitly configured migration, a Status edit on an unclaimed baseline row may replace or clear only configured bots' canonical reaction on that root; it cannot affect new or human-claimed roots, human reactions, or any other Notion property.

The Slack adapter consumes structured `reaction_added` and `reaction_removed` events for message items. It accepts only configured human actors' canonical status reactions, silently claims the event before ordinary agent dispatch, and never wakes a model or posts a reply. Prose rendering of a system event is not an authentication or parsing boundary.

A status command or, after a short debounce, a human event makes the projector refetch the exact message, verify it is a root, and upsert the row by `channel_id:thread_ts` without scanning other roots.

Processing is idempotent. Deduplicate Slack retries by event ID and, when several apps observe one action, by a stable logical event key. A status-change timestamp never moves backward. A validated event supplies its timestamp; reconciliation without one uses observation time and records that provenance.

A full reconciliation runs when the projector's job loads with nothing queued and, after a command, once the last one has aged past its interval; never on a timer. It applies queued commands between rows and repairs dropped, delayed, duplicated, or out-of-order events and Notion write failures.

## Verification and release

Verify that each lifecycle record queues one status command and nothing else writes a root reaction; a fixed-time wake pending at run end projects `scheduled`, a condition-gated one `waiting`; an owner-requested status survives it; startup recovers an interrupted run; closure records lifecycle, posts one report, and queues the closed status; a human status blocks bot commands and a conditional command needs the status it names; status reduction covers every holder and count case and `hand`; events converge after retries and reordering without waking a model; Notion preserves page bodies, comments, and unrelated properties; and mode reactions never alter status, a human mode wins and its removal restores the default, and a failed mode read says nothing. Live acceptance moves a root through each bot status and has the configured human change it while Notion follows.
