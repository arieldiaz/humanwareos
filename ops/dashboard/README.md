# Dashboard data

The private dashboard at `/dashboard/` is a static page ([`surfaces/domain/dashboard/`](../../surfaces/domain/dashboard/)) that reads a summary feed and loads history separately. `dashboard.py` builds that file from the [health event log](../health/README.md), with no model and no network. The log's own code does every nutrition sum; this job only arranges days and weeks. Standard library only.

The dashboard has three app pages that share a bottom menu, the same three as the phone app: Home (`/dashboard/`), Helm (the private domain's own home) and Actions (`/dashboard/actions/`). None has a site header or page title. The home's heading is the week's number; under it, one chart of the current week and the macros in grams. It says when the data was built only when that is stale or unreadable. Actions shows every capture (voice, photo, meal, library, note), which the page cannot yet perform and says so. Settings (`/dashboard/settings/`, the gear on the other two) lists each entry of `integrations` (Apple Health, then Oura, Apple Watch, Withings, OMRON and any other writer found) with its status, what it supplies and its latest data, and when the data was built; the Withings row links to its [connect page](../health/IMPORTERS.md) until its data arrives directly rather than through Apple Health. The chart's axis is calories and stops at 2,000 until a day or its burn goes higher: each bar is the calories as logged, split by the calories each macro supplies with protein at the bottom and the day's protein in grams written on that segment; a thin red line, unlabeled, is the protein target, drawn on the calorie axis from `targetEnergy`; a dotted dark line is what the day burned, so the gap above a bar is the deficit. Days are named by one letter. The table under the chart gives protein, carbs and fat in grams, and gains burned and delta (eaten minus burned) once a source supplies calories burned. A day with nothing logged is a dashed stub and a dash, never a zero. Main data is blue, orange and green; red is kept for the target line. A second page, `/dashboard/day/`, is for looking closer and is not part of the home: today as a waterfall, where each entry is a bar that starts where the day stood before it and rises by its calories, stacked by macro, in time order with its type underneath. The file carries more than the pages draw (meals, five weeks, sleep, weight, workouts, the week's review); other readers, and later versions of the page, use it. Every page marks the data stale after twenty minutes and says so when the file cannot be read.

## Commands

`HUMANWARE_DATA_ROOT` names the data root. The time zone decides what today is; pass it with `--tz` or set `HUMANWARE_TIME_ZONE`.

```sh
python3 ops/dashboard/dashboard.py --tz <zone> [--targets FILE] [--weekly-reviews DIR] build
python3 ops/dashboard/dashboard.py --tz <zone> [--targets FILE] [--weekly-reviews DIR] print
```

`build` writes `generated/dashboard/current.json` whole (a temporary file, then a rename), mode 0600, and prints what it wrote. `print` writes the same document to standard output and touches nothing. The file is rebuildable and never an authority: deleting it loses nothing. Private entries never reach it. A refusal exits 2 with one line on standard error and writes nothing.

## Workouts and health

The private /dashboard/workouts/ page reads /dashboard/history.json only, served no-store from generated/dashboard/history.json. The same build writes both feeds separately, each by atomic rename, mode 0600. The history feed carries every standing non-private workout and allowlisted measurement, not free text or IDs. Food has its own Explore page. Swim distances are yards; other distances are miles. Tracks use elapsed seconds including pauses, cumulative meters and optional interval BPM. Selecting a session shows each available heart-rate observation separately as a dot and a table row. A legacy session has a point at its recorded duration, never a reconstructed line. Daily totals count active duration by the logged local start day. Sending all history again from the updated iPhone fills older sessions.

## Targets

The owner's targets are a small file in the data plane, named by `--targets` or `HUMANWARE_DASHBOARD_TARGETS`. Without it the page draws no target lines.

```json
{
  "trackingStart": "2026-03-03",
  "targets": [
    {"from": "2026-03-03", "proteinG": 100},
    {"from": "2026-06-01", "proteinG": 120}
  ]
}
```

A row applies from its day until the next row; its keys are the health log's nutrient names. Days before `trackingStart` are drawn as outlines: kept for interest, not counted as tracked. A week's target is the sum of its days' targets, so a target that starts midweek is not owed for the days before it.

## What the file holds

`schemaVersion`, `generatedAt`, `timeZone`, `today`, `trackingStart`, `targets` (today's), `unreadableLines`, and:

- `days`: five whole weeks ending this Sunday. Each day has `future`, `official`, `food` (`count`, `totals`, and `energy`: the calories each macro supplies at 4, 4 and 9 kcal a gram, with alcohol at 7 when there is some), its `targets` and `targetEnergy` (the same targets in calories, so a protein target can be drawn on a calorie axis), `burn` (`totalCalories`, `activeCalories`, `steps`, `estimated`: active energy as measured plus resting energy; a total the source gave whole stands, and where resting energy is recorded by the hour, a day still under way or one whose resting energy is under nine tenths of the median of the four weeks before takes that median instead and is `estimated`), `sleep` (`totalSleepSeconds`, `score`), `weightKg`, and `workouts`.
- `weeks`: one per week, with `daysElapsed`, `daysLogged`, food `totals` over the logged days, `targets`, workout count and duration, and average sleep and burn. A day with no food log is unknown, not zero, so it is left out of sums and averages.
- `meals`: today's food entries with their items, totals, and `energy` (the same split by macro as a day's). `timeline`: today's running total after each meal.
- `review`: when `--weekly-reviews` names a directory holding `<YYYY-Wnn>/review.md`, the bullets under `## Priorities` and, under `## Open items carried forward`, each plain line as a group with the bullets after it. A bullet wholly in parentheses is a placeholder and is dropped.
- `integrations`: one row each for Apple Health (`connected` once its importer's state file in `operations/state/health/` exists, with `lastAt` the last import), then Oura, Apple Watch, Withings and OMRON, then any other writer that wrote in the last thirty days (imported history names apps and phones from years ago, which are not integrations now). A writer is recognized in an entry's `via`, the app or device Apple Health names, or in the entry's source when it has an importer of its own. Each is `live` with its latest data and what it supplies (from the domains it wrote; every Apple Health measurement without a domain of its own is `other measurements`), or `no_data` with what it is for; `through` is `Apple Health` when the data arrived that way. Entries logged by hand or by an agent are not integrations.

## What the instance supplies

- A job that runs `build` every few minutes and when the health log's directory changes, with the two paths above in its environment.
- A route that serves `generated/dashboard/current.json` at `/dashboard/data.json` with `Cache-Control: no-store`, and an entry in the route manifest.

## Tests

```sh
python3 -m unittest discover -s ops/dashboard
```

Made-up events in a temporary data root. They prove the arrangement, the target rules, and that private entries stay out; they do not prove the page's drawing.
