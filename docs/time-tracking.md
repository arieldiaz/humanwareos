# Time tracking

A raw record of where the owner's day goes, on screen and off, kept on the owner's own machines and readable without this software. It records; it never scores.

Budget: 800 words. Over it, consolidate.

## Two layers

**Tags** are declared: what the owner says they are doing (a project, kids, cooking), started and stopped by hand or added afterwards as a range. They are the truth about the day, and the only record of time away from a screen.

**Activity** is automatic: which application was in front, in spans. It is the evidence under the tags. Where the system already keeps it, as Screen Time does, that record is imported; the Mac app's own tracker is optional and adds window titles.

A source that already records something is imported, never logged by hand: workouts and sleep from the phone's health store, meals from the meal log ([`ops/meals/`](ops/meals/)).

## Tags

A tag is a category and, usually, one detail under it. Categories are an instance's own list in `categories.json`, five to seven at the top with a fixed set of details under each; the shipped list is generic, the file is written once when missing and read each time the menu is built. Free text goes in `note`.

- One tag runs per device. Starting one ends the running one at that instant.
- Only the owner ends a tag: now, or at an earlier time to correct a forgotten stop. Lock, sleep, quit and relaunch never end one, because tagged time is often spent away from the Mac.
- A range is added closed: end after start, not in the future, at most 24 hours. It may overlap the running tag and other ranges, and changes no other row.

On the Mac the menu starts, stops and back-fills tags, Control-Option-T opens it, and the menu bar shows the running tag and its elapsed time.

## Activity on the Mac

The tracker samples every 5 seconds: frontmost application, the focused window's title, and seconds since the last input. A sample equal to the open span extends it; a different one closes it at that moment and opens the next. The open span's end is written at every sample, so a crash costs at most one sample. A gap of more than three sample intervals starts a new span.

Each span has one state: `active`, `idle` (no input for 3 minutes, a setting), `locked`, or `asleep`. Idle begins at the last input, not when it is noticed. A locked or sleeping Mac records no title.

It is off until the owner starts it from the menu. Window titles need the Accessibility permission, asked for at the first start; without it applications are still recorded.

## Privacy

Nothing leaves the Mac except by the export below. An exclude list in `settings.json` names applications by bundle identifier; their titles are never read and are recorded as `excluded`. It ships with the common password managers.

## Storage

One SQLite file per Mac at `~/Library/Application Support/HumanwareOS/TimeTracking/timetracking.sqlite3`, with `settings.json` and `categories.json` beside it. The menu opens the folder.

`activity`: `id`, `start_ts`, `end_ts` (ISO 8601 with offset), `device`, `state`, `app_bundle_id`, `app_name`, `window_title`, `url`, `domain`.

`context` (the tags): `id`, `start_ts`, `end_ts` (empty while running), `device`, `category`, `detail`, `note`, `source` (`menu` or `range`).

Durations are derived, never stored. Storage holds no aggregation; every report is computed on top.

## Export

The menu exports each table as CSV for the last 30 days. Reaching a dashboard means the host reading these files over a path the instance already has; no third-party service or account is in it.

## Build order

1. Mac activity tracker. Built.
2. Tags on the Mac. Built.
3. Tags on the phone and the Watch, with every device's tags in one log on the host.
4. Screen time import on the host: the Mac's own record, and the phone's if it can be read.
5. Health import on the phone: workouts and sleep.
6. Gap view: untagged spans assigned after the fact, with suggestions from activity.
7. Views: a day's timeline, totals by category and application.

## Open items

- **The Mac's Screen Time record** is a private system database, not an export. On one Mac it was readable and held four weeks of per-application usage with start and end times. A system update may close it.
- **Phone screen time.** Apple has no export, and its report extension cannot send usage anywhere. Since iOS 26.4 an app can read per-application usage, but installed builds are granted that only in the EU; development-signed builds are documented to work everywhere and are the next test. The Mac's record held no phone usage.
- **Private browsing windows** are not identified, so the tracker records their titles like any other.
- **Idle reaches back one span.** Titles that changed after the last input stay `active`, at most the idle threshold per absence.
- **Unproven on a real desktop:** the tag menu and its two panels, and the tracker's lock and wake changes. Its applications and titles have been recorded on an owner's Mac.
