# Time tracking

A raw record of where the owner's day goes, on screen and off, kept on the owner's own machines and readable without this software. It records; it never scores.

Budget: 800 words. Over it, consolidate.

## Two layers

**Activity** is automatic: what the Mac had in front, in spans. It needs no habit.

**Context** is declared: what the owner says they are doing (work on a project, kids, a workout), switched from a picker on the Mac, the phone and the Watch into one log. Where the two disagree, context is the truth and activity is the evidence under it. Context is a habit, so it runs as a four-week benchmark before anything is built on it.

A source that already records something is imported, never logged by hand: workouts and sleep from the phone's health store, meals from the meal log ([`ops/meals/`](ops/meals/)).

## Activity on the Mac

The Mac app samples every 5 seconds: frontmost application (bundle identifier and name), the focused window's title, and seconds since the last keyboard or pointer input. A sample equal to the open span extends it; a different one closes it at that moment and opens the next. The open span's end is written at every sample, so a crash costs at most one sample and no span is left open. A gap of more than three sample intervals starts a new span instead of stretching the old one.

Each span has one state: `active`, `idle` (no input for 3 minutes, a setting), `locked`, or `asleep`. Idle begins at the last input, not when it is noticed. A locked or sleeping Mac records no title.

Tracking is off until the owner starts it from the menu, and the same item pauses it. Window titles need the Accessibility permission, asked for when tracking starts; without it the tracker still records applications and says titles are missing.

## Privacy

Nothing leaves the Mac except by the export below. An exclude list in the settings file names applications by bundle identifier; their titles are never read, and their spans keep the application and record the title as `excluded`. It ships with the common password managers. Private browsing windows are meant to be `excluded` too; see Open items.

## Storage

One SQLite file per Mac at `~/Library/Application Support/HumanwareOS/TimeTracking/timetracking.sqlite3`, with `settings.json` beside it, written once with the defaults and read when tracking starts. The menu opens the folder.

`activity`: `id`, `start_ts`, `end_ts` (ISO 8601 with offset), `device`, `state`, `app_bundle_id`, `app_name`, `window_title`, `url`, `domain`.

`context`: `id`, `start_ts`, `end_ts`, `device`, `category`, `detail`, `note`, `source`.

Durations are derived, never stored. Storage holds no aggregation; every report is computed on top. Categories are an instance's own list in an editable file, five to seven at the top with a fixed set of details under each; free text goes in `note`.

## Export

The menu exports a table as CSV for a date range. A Mac may also name a folder in its settings, to which closed days are exported daily; an instance points that at a folder it already syncs to its host, which is how the data reaches a dashboard. No third-party service or account is in this path.

## Build order

1. Mac activity tracker: applications, window titles, idle, lock and sleep, exclude list, start and pause, CSV export of the last 30 days. Built.
2. Browser address and domain for the frontmost tab, private windows, and the daily export folder.
3. Context picker on the Mac (menu bar and hotkey), then the phone and the Watch, into one log on the host.
4. Health import on the phone: workouts and sleep.
5. Gap view: untracked spans assigned after the fact, with rule-based suggestions.
6. Views: a day's timeline, totals by category and application.

## Open items

- **Private browsing windows** are not yet identified in any browser, so they are recorded like any other.
- **Phone screen time.** Apple has no export, and its report extension cannot send usage anywhere. Since iOS 26.4 an app can read per-application usage, but installed builds are granted that only in the EU; development-signed builds are documented to work everywhere and are the next test. A Mac's record of a phone sharing Screen Time across devices is the unproven fallback.
- **Browser addresses** need a per-browser Automation permission beyond Accessibility; unproven on a signed build.
- **Idle reaches back one span.** Titles that changed after the last input stay `active`, at most the idle threshold per absence.
- **On a real desktop** only the lock state has been read. Applications, titles, lock and wake changes and the menu have not run on an owner's Mac.
