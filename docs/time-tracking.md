# Time tracking

A raw record of where the owner's day goes, on screen and off, kept on the owner's own machines and readable without this software. It records; it never scores.

Budget: 700 words. Over it, consolidate.

## Two layers

**Activity** is automatic: what the Mac had in front, in spans. It needs no habit and stays on once the owner turns it on.

**Context** is declared: what the owner says they are doing (work on a project, kids, a workout), switched from a picker on the Mac, the phone and the Watch into one log. Where the two disagree, context is the truth and activity is the evidence under it. Context is a habit, so it runs as a four-week benchmark before anything is built on top of it.

A source that already records something is imported, never logged by hand: workouts and sleep from the phone's health store, meals from the meal log ([`ops/meals/`](ops/meals/)).

## Activity on the Mac

The Mac app samples every 5 seconds: frontmost application (bundle identifier and name), the focused window's title, and seconds since the last keyboard or pointer input. A sample equal to the open span extends it; a different one closes it and opens the next. The open span's end is written at every sample, so a crash or power loss costs at most one sample and no span is left open. A gap of more than three sample intervals starts a new span instead of stretching the old one.

Each span has one state: `active`, `idle` (no input for 3 minutes, a setting), `locked`, or `asleep`. Idle begins at the last input, not at the moment it is noticed.

Tracking is off until the owner starts it from the menu, and the same item pauses it. Window titles need the Accessibility permission, asked for when tracking starts; without it the tracker still records applications and says titles are missing.

## Privacy

Nothing leaves the Mac except by the export below. An exclude list in the settings file names applications by bundle identifier; their spans keep the application and record the title as `excluded`. It ships with the common password managers. A window the tracker can identify as private browsing is recorded as `excluded`; until that identification is proven for a browser, its private windows are recorded like any other and this document says so under Open items.

## Storage

One SQLite file per Mac at `~/Library/Application Support/HumanwareOS/TimeTracking/timetracking.sqlite3`, with the settings file `settings.json` beside it. The menu opens the folder.

`activity`: `id`, `start_ts`, `end_ts` (ISO 8601 with offset), `device`, `state`, `app_bundle_id`, `app_name`, `window_title`, `url`, `domain`.

`context`: `id`, `start_ts`, `end_ts`, `device`, `category`, `detail`, `note`, `source`.

Durations are derived, never stored. Storage holds no aggregation; every report is computed on top. Categories are an instance's own list in an editable file, five to seven at the top with a fixed set of details under each; free text goes in `note`.

## Export

The menu exports each table as CSV for a date range. A Mac may also name a folder in its settings, to which closed days are exported once a day; an instance points that at a folder it already syncs to its host, which is how the data reaches a dashboard. There is no third-party service, account or server in this path.

## Build order

1. Mac activity tracker: applications, window titles, idle, lock and sleep, exclude list, start and pause, CSV export.
2. Browser address and domain for the frontmost tab, private windows, and the daily export folder.
3. Context picker on the Mac (menu bar and hotkey), then the phone and the Watch, into one log on the host.
4. Health import on the phone: workouts and sleep.
5. Gap view: untracked spans assigned after the fact, with rule-based suggestions.
6. Views: a day's timeline, totals by category and application.

## Open items

- **Private browsing windows** are not yet identified in any browser.
- **Phone screen time.** Apple has no export of it. Whether the phone app can read usage at all, and at what grain, is being tested; it enters the build order only if it can.
- **Browser addresses** need a per-browser Automation permission beyond Accessibility; unproven on a signed build.
- **Nothing here has run on an owner's Mac yet.**
