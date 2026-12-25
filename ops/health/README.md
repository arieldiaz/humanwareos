# Health event log

One append-only record of what happened to the owner's body: meals, sleep, readiness, activity, heart, weight, body measurements, blood pressure, workouts, check-ins, sensations, medication, fasts. `health.py` is the only writer. It validates what protects arithmetic and does every sum; an agent or an importer supplies the events. Standard library only.

The [meal log](../meals/README.md) is the food front end of this log, not a second store. [Importers](IMPORTERS.md) bring in Apple Health, Oura and Withings data through the same writer.

## Commands

`HUMANWARE_DATA_ROOT` names the data root. The time zone decides which day an event belongs to; pass the instance's with `--tz`, or set `HUMANWARE_TIME_ZONE`.

```sh
python3 ops/health/health.py --tz <zone> add < event.json
python3 ops/health/health.py --tz <zone> revise <id> [--source S] < fields.json
python3 ops/health/health.py --tz <zone> remove <id>
python3 ops/health/health.py --tz <zone> day [YYYY-MM-DD | today | yesterday] [--include-private]
python3 ops/health/health.py --tz <zone> range <first day> <last day> [--include-private]
python3 ops/health/health.py query [--domain D] [--type T] [--source S] [--from DAY] [--to DAY] [--limit N] [--include-private]
python3 ops/health/health.py --tz <zone> food-period week today --tracking-start YYYY-MM-DD
python3 ops/health/health.py rebuild
python3 ops/health/health.py sql "SELECT ..."
python3 ops/health/health.py --tz <zone> migrate-meals
```

An event on standard input:

```json
{
  "domain": "weight",
  "type": "weigh_in",
  "occurredAt": "2026-03-04T08:05:00-05:00",
  "source": "scale",
  "externalId": "the provider's own id for it",
  "payload": {"weightKg": 80.5},
  "privacy": "normal",
  "note": "optional, the owner's words"
}
```

`domain` is one of `food`, `sleep`, `readiness`, `activity`, `heart`, `weight`, `body_measurement`, `blood_pressure`, `workout`, `checkin`, `sensation`, `medication`, `fast`, `metric`, `private`. `metric` holds every Apple Health measurement that has no domain of its own, one HealthKit identifier (less its prefix) in `payload.metric`; [IMPORTERS.md](IMPORTERS.md) has its types. `type` is a lowercase name within the domain that the writer chooses. `source` names who wrote it (`meals`, `oura`, `withings`, `agent`, `owner`). `occurredAt` is ISO 8601 and may not be in the future. `day` is derived from `occurredAt` in the time zone; a provider that assigns its own day (Oura's sleep belongs to the day you woke) may supply it. `privacy` is `normal` or `private`. Refusals exit 2 with one line on standard error and write nothing.

**Validated:** only numbers that get summed or averaged. Food `payload.items` is a list of foods whose `kcal`, `proteinG`, `carbsG`, `fatG`, `fiberG`, `sugarG`, `saturatedFatG`, `sodiumMg`, `alcoholG`, `caffeineMg` and `waterMl` are numbers in range; `weight` needs `weightKg`; `blood_pressure` needs `systolic` and `diastolic`; and the listed numeric fields of `sleep`, `readiness`, `activity`, `heart`, `body_measurement` and `workout` (see `NUMBERS` in `health.py`) must be numbers in range when present. Every other payload field is allowed and kept as written. There are no tables for rules, preferences, schedules or artifacts.

**Idempotent import:** an event with a `source` and `externalId` that are already on file is not written again. `add` prints `{"status": "exists", "entry": …}` naming the entry that stands and exits 0. A provider that changes a record after the fact (a day's step count, a corrected reading) is handled by importers through `Log.upsert`: it adds the entry, restates it only when the provider's numbers differ, keeps what the owner set (privacy, note), and does not bring back an entry the owner removed.

**Corrections** are new events. `revise` names the fields that change and the rest carries over; an entry keeps its domain. With `--source S` it refuses any entry another source wrote, as if it did not exist; the MCP bridge uses this so a door corrects only its own entries. `remove` ends it. Nothing is edited or deleted.

## Reading

`day` prints the day's standing entries and what they add up to (a day holds a `metric` row for each of a hundred Apple Health measurements, so `domains` counts them and `entries` leaves them out; `query --domain metric --from D --to D` lists them): food totals, the night's sleep (a night two sources wrote counts once: the source with the most sleep stands), the weights, and blood-pressure sessions (readings within ten minutes of the one before are one session, averaged). `range` prints that summary for each day, empty days included, for at most a year. `query` filters standing entries. All three read straight from the event files, so they are never stale, need no build step, and apply the privacy rule in one place. The SQLite view is for questions these do not answer.

**Private:** an entry whose `privacy` is `private`, or whose domain is `private`, is left out of `day`, `range`, `query`, the meal commands and the index unless `--include-private` is passed on that command. The index never contains private entries and has no flag to.

## Meal periods

`food-period day|week|month|quarter|year [anchor]` selects the local calendar period containing the anchor (default today; weeks start Monday). Supply the dashboard’s `trackingStart` as `--tracking-start` to exclude trial entries. Without it the full history is available. Python callers can use `food_period(root, first, last, today, tracking_start)` with inclusive dates for any 1–366 day window.

`daysElapsed` counts eligible dates through today; `daysLogged` counts those with at least one visible food entry, not necessarily complete days. Each day reports `logged`, `unlogged`, `beforeTracking` or `future`. Only logged days have totals and standing `entryIds` (match to `day` for drill-down). Empty periods have null totals and averages. A measured zero counts. Each nutrient’s `dailyAverage` divides by its own `daysReported`; optional estimates describe reported amounts only. Surface nonzero `unreadableLines` as incomplete coverage. A missing or stale index is an error, never an empty period.

## The SQLite view

Each changed writer batch refreshes the view once before releasing the log lock. Scheduled and manual rebuilds use the same lock. If SQLite fails after an append, the writer warns on stderr; the event is already durable. Rebuild the index, do not repeat the capture.

`generated/indexes/health/index.sqlite`, mode 0600, built by `rebuild` from the event files and swapped in whole. It is never an authority: deleting it loses nothing, and the same files rebuild the same rows. Tables: `events` (standing entries with payload JSON), `food_day`, `sleep_night`, `weight_series`, `bp_session`, and `meta`. `sql` runs one read-only `SELECT` (no `ATTACH`, `PRAGMA` or writes, at most 1,000 rows) and adds `"stale"` when the log has changed since the build. Day tables are filled by the same code that `day` uses, so the two agree.

## Storage

`$HUMANWARE_DATA_ROOT/evidence/health/events/<yyyy-mm>.jsonl`, mode 0600, one event per line, filed by the month it was recorded. Each line has `schemaVersion`, `event` (`logged`, `revised`, `removed`), `id`, `recordedAt`, and for the first two the whole entry: `occurredAt`, `day`, `domain`, `type`, `source`, `externalId`, `payload`, `privacy`, `note`. A `removed` line carries the id, `domain`, `day`, `source` and `externalId`. The entry that stands is the last line for its id; sums are computed on every read and never stored. A line that cannot be read, such as one cut short by a crash, is passed over and never joined to the next write; every command then reports `unreadableLines`, which is worth telling the owner, because an entry may be missing. One writer at a time holds a lock in that directory.

## Moving the old meal log

Meals logged before this log existed are in `evidence/meals/events/`. That is evidence: it is read, never edited or deleted. `migrate-meals` replays every event there into this log, keeping ids, history and times, and prints `migrated`, `alreadyThere`, `conflicts` and `unreadableLines`. Run it once after the release that carries the meal front end, before logging more meals (until then the meal commands see an empty log); running it again adds nothing. A conflict is an old capture whose id a newer entry already holds; it is listed and skipped. After the run nothing reads the old directory, and the command can be deleted from `health.py`.

## Tests

```sh
python3 -m unittest discover -s ops/health
```

Made-up events in a temporary data root. They do not prove any provider's numbers are right, only that the log keeps them honestly.
