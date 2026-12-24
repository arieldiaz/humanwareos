# Apple Health, Oura and Withings importers

`apple_health.py`, `oura.py` and `withings.py` pull the owner's data into the [health event log](README.md) with no model in the loop: plain code. Oura and Withings are run by the host on a schedule, and `oauth.py` holds what they share. Apple Health needs no credential at all and is run by capture intake whenever the phone sends a document. Standard library only.

| Provider | Brings in | Events |
| --- | --- | --- |
| Apple Health | everything an ordinary iOS app may read from it: energy burned and steps, sleep, weight, body fat, blood pressure, workouts, and every other quantity and category type HealthKit defines | `activity` (`daily`), `sleep` (`period`), `weight`, `body_measurement` (`composition`), `blood_pressure`, `workout` (`session`), and `metric` (`daily`, `sample`, `category`, `record`) |
| Oura | sleep periods, daily sleep score, daily readiness, daily activity, workouts | `sleep` (`period`, `score`), `heart` (`sleep_summary`: lowest and average heart rate and HRV from the sleep record, no raw stream), `readiness`, `activity`, `workout` |
| Withings | weight, body composition, blood pressure (and a pulse-only reading) | `weight`, `body_measurement`, `blood_pressure`, `heart` |

Every Oura and Withings event is written with `source` `oura` or `withings` and the provider's own id as `externalId`, so a re-run creates no duplicates; a record the provider changed afterwards (a day's steps, a corrected weight) is restated, and one the owner removed stays removed. A record the log refuses (a number out of range) or cannot read is skipped and counted in the run's output; the run still succeeds. Withings groups marked as possibly another person's on a shared device are skipped and reported. A record deleted at the provider is not removed here.

## Apple Health

Apple Health already collects what the owner's devices write (Oura sleep, Withings weight, OMRON blood pressure, Apple Watch workouts and energy), so one iOS read permission replaces three vendor integrations. The iPhone app reads Apple Health with read-only HealthKit (the last 14 days of daily rows, and every reading of the types a person measures on purpose, across all time) and queues one JSON document as an ordinary capture, `file` with context `health`; [capture intake](../../services/voice-intake/README.md) stores it as evidence like any capture and runs the importer on the stored file. No endpoint, token or secret is involved, and no agent or model sees it.

```sh
python3 ops/health/apple_health.py --tz <zone> import <document.json>
```

Output is one JSON line of counts (`read`, `created`, `revised`, `unchanged`, `removed`, `skipped`). Exit 0 succeeded, 1 failed (message on standard error, never a value from the document). On success it records `operations/state/health/apple_health.json`, holding only when it last ran; the [dashboard](../dashboard/README.md) reads that file's existence to say Apple Health is connected before any data arrives. Records the log refuses or cannot read are skipped and counted; the run still succeeds. The document is `schema` `humanware.apple-health/1`: the new arrays (`metrics`, `samples`, `categories`, `records`) are optional fields of `/1`, not a `/2`, so a document from an older build still imports and an older importer ignores what it does not know. `apple-health.fixture.json` is one exactly as the app encodes it, and the app's tests and this importer's tests both read it.

The app sends what HealthKit gave it and nothing computed, and every sum is here. Each event's payload names the app or device that wrote the sample (`via`); a daily sum has no single writer (HealthKit has already counted each moment once), so it says `Apple Health`. Every event is keyed by a stable id, so a document sent again changes nothing and a changed day is restated.

| Document | Event |
| --- | --- |
| `days`: active and resting energy (kcal), steps | `activity` `daily`, `externalId` `activity:<day>`, `day` as the phone's calendar made it, `activeCalories`, `restingCalories`, `steps`, and `totalCalories` only when both active and resting are known (resting energy is never invented). A day with neither active energy nor steps is skipped. |
| `weights` | `weight` `weigh_in`, `weightKg`, `weight:<sample UUID>` |
| `bodyFat` (a fraction) | `body_measurement` `composition`, `fatRatioPct` in percent, `body_fat:<sample UUID>` |
| `bloodPressure` | `blood_pressure` `reading`, `systolic`, `diastolic`, `bp:<correlation UUID>` |
| `sleep` (stage intervals) | one `sleep` `period` per night, `sleepType` `long_sleep`, `externalId` `sleep:<day>`, `day` the local day the sleep ended: asleep, deep, REM, light (core), awake and in-bed seconds, each with overlaps counted once. |
| `workouts` | `workout` `session`, `activity`, `durationSeconds`, `calories` (active energy), `distanceMeters`, `workout:<UUID>` |

**Every other measurement** is a `metric` entry, `source` `apple_health`, with the HealthKit identifier less its prefix as `payload.metric` and a stable `externalId`, so a sent-again day changes nothing and a changed day is restated. There is no table that maps the 120 identifiers onto the domains above.

| Document | Event |
| --- | --- |
| `metrics` (one quantity type, one local day, HealthKit's own statistics) | `metric` `daily`, `daily:<Type>:<day>`, `unit`, and `sum` for a cumulative type or `min`, `avg`, `max`, `last` (most recent) for a discrete one. A `%` unit arrives as HealthKit's fraction and is stored as percent. HealthKit gives no sample count with statistics, so there is none. |
| `samples` (types measured on purpose: BMI, lean body mass, height, waist, blood glucose, body and basal temperature, blood alcohol, spirometry) | `metric` `sample`, `sample:<Type>:<sample UUID>`, `unit`, `value`, `via` the app that wrote it. Weight, body fat and blood pressure keep their own arrays and events, and are now sent across all time. |
| `categories` (one category type, one local day, one value) | `metric` `category`, `category:<Type>:<day>:<value>`, `value` (HealthKit's own number), `count`, `seconds`. |
| `records` (electrocardiograms, states of mind, GAD-7 and PHQ-9) | `metric` `record`, `record:<Type>:<UUID>`, a few HealthKit numbers by name (`classification`, `averageHeartRate`, `valence`, `score`, `risk`), `via`. |

**History.** The app's Send all history control sends the daily rows (`days`, `metrics`, `categories`) of every day Apple Health holds, 60 days at a time, as documents of the same shape under 2 MB each; the importer treats them like any other. A day already imported is `unchanged`, a changed one is restated. A first import of five years of 136 types is about 214,000 `metric` entries.

**Private.** Rows for these identifiers are written with `privacy` `private`, so they stay out of `day`, `range`, `query`, the index and the dashboard unless asked for: BasalBodyTemperature, BleedingAfterMenopause, BleedingAfterPregnancy, BleedingDuringPregnancy, BreastPain, CervicalMucusQuality, Contraceptive, HotFlashes, InfrequentMenstrualCycles, IntermenstrualBleeding, IrregularMenstrualCycles, Lactation, MenopausalState, MenstrualFlow, OvulationTestResult, PelvicPain, PersistentIntermenstrualBleeding, Pregnancy, PregnancyTestResult, ProgesteroneTestResult, ProlongedMenstrualPeriods, SexualActivity, VaginalDryness (reproductive and sexual health), and StateOfMind, GAD7Assessment and PHQ9Assessment (mental health). The list is `PRIVATE` in `apple_health.py`; a test holds each name to a type the app reads. What the owner set on an imported entry (privacy, note) survives a restated day.

**Sleep.** Each app's intervals are grouped into sleeps (a gap over two hours starts another), each ending on a local day. Per day the app with the most time asleep names the night, and its numbers stand; apps are never added together, and a nap on the same day is not added to the night. Deep, REM and light are written only when the app gave stages, and awake only when it gave awake intervals. A night that ended before the document's `fromDay` is skipped, because the window may have cut it. If Apple Health holds only in-bed time for a night, no sleep is written.

**Alongside the others.** Sleep is counted once whichever sources wrote the night (`sleep_night` keeps the source with the most sleep). The same weigh-in or workout that Withings or Oura also imported is a second entry from another source; the dashboard shows the latest weight and lists each workout, so running both Oura or Withings and Apple Health lists a workout twice. Turn one off rather than expect them to be matched.

## Commands

```sh
python3 ops/health/oura.py --tz <zone> sync [--since YYYY-MM-DD]
python3 ops/health/withings.py --tz <zone> sync [--since YYYY-MM-DD]
```

`sync` pulls everything the first time and afterwards what changed since the last good run with a safety overlap (a week for Oura, whose ring syncs late; a day for Withings). `--since` reaches back again. Sync state is `operations/state/health/<provider>.json` (a cursor, the time and counts of the last good run, no secrets); losing it only repeats a backfill. A run holds a lock per provider. Output is one JSON line of counts. Exit 0 succeeded, 1 failed (message on standard error, never a secret), 3 not authorized yet (no refresh token is stored).

## Credentials

One file per provider, `<dir>/<provider>.json`, in the directory `HUMANWARE_HEALTH_CREDENTIALS_DIR` names. The instance chooses it: outside source and outside the data root, mode 0700, the file mode 0600. The file holds `clientId`, `clientSecret` and `refreshToken` and is replaced whole, by a temp file in the same directory and a rename, so a reader sees the old file or the new one. Nothing else holds these values: no secret manager, no environment, no state file. This is the owner-entered exception in [`AGENTS.md`](../../AGENTS.md): a key for a read-only personal data connection, written only by this code.

The file is written by two things. The [connect page](#connecting-withings) saves the keys and, after sign-in, the first refresh token. `sync` replaces the refresh token on every run, because both providers rotate it (see below); a writer takes the directory lock first, so none rewrites a stale copy. The new token is stored before the new access token is used. If it cannot be stored (three tries) the run stops before pulling anything and says to connect again; for Oura the old token is already spent, for Withings it stays valid a few hours. Access tokens are never stored. Deleting the file is the revoke path: nothing can sync until the owner connects again.

## What the providers' current documentation says

Read on 2026-12-13.

- **Oura API v2.** Authentication is OAuth2 only; the authentication page documents no personal access tokens. Authorize `https://cloud.ouraring.com/oauth/authorize`, token `https://api.ouraring.com/oauth/token`. The refresh token is single-use: every refresh returns a new pair and invalidates the old. PKCE (S256) is recommended. A non-empty `User-Agent` is required. The redirect URI must exactly match one registered on the app. Scopes needed: `daily` and `workout`.
- **Withings.** OAuth2 authorization code flow, scope `user.metrics`. Authorize `https://account.withings.com/oauth2_user/authorize2`, token `POST https://wbsapi.withings.net/v2/oauth2` with `action=requesttoken`, using the client secret in the body (signing is the alternative). The authorization code lives 30 seconds. The access token lasts 3 hours, the refresh token 1 year. Every refresh returns a new refresh token and the old one expires 8 hours after the new one is issued or once the new access token is used. The `redirect_uri` must be set as a Callback URL on the app and match it. Withings accepts only https callbacks and refuses `localhost`, so the redirect cannot land on the host itself; it lands on the connect page below.

## Connecting Withings

`services/withings/withings_connect.py` is a small service that listens on loopback and that the instance's web server mounts on its private origin at `/withings/`. It uses only the standard library. The origin comes from the instance's `config/surfaces/domain.json` (`privateOrigin`) and the listen address from `config/services/withings.json` (`listen`, loopback only; `mount`, default `/withings/`), so the callback Withings must be given is `<privateOrigin>/withings/callback`. The redirect happens in the owner's own browser, so the callback only has to be reachable from his phone.

1. At <https://developer.withings.com/dashboard/> create an application (the free public data API) with the page's callback URL, which the page shows with a copy control. The page itself carries these steps, numbered, beside the fields they refer to. Copy its client id and client secret.
2. On the phone, open `<privateOrigin>/withings/`, paste both, and tap Connect.
3. Sign in at Withings with the account that has the scale or cuff and allow access to health measurements.
4. The browser returns to the page, which says Withings is connected and shows the last sync and its counts. The first sync, started at once, pulls the whole history; the hourly job keeps it current.

Connect saves the keys and sends the browser to Withings with a random state that works once and expires in ten minutes. The callback checks the state, trades the code at once (Withings' lives thirty seconds), stores the refresh token and starts `withings.py sync` in the background. A failed exchange says so in plain words and keeps the keys, so Connect can be tapped again without typing them. Disconnect deletes the credentials file. The secret is a password field with autocomplete off and is never in any response, a URL, a log line or an error; every response is `no-store`; a form post is refused unless its `Origin` or `Referer` is the private origin. Oura has no connect page and no `auth` command: until it has one, its file must be written by hand in the format above, and `sync` exits 3 without it.

## What the instance supplies

The framework ships the code; the instance schedules it, as it does for the other jobs.

- `services/health/run.sh` in the instance, in the style of `services/reviews/run.sh`: it sets `HUMANWARE_HEALTH_CREDENTIALS_DIR`, runs `oura.py` or `withings.py` with the arguments given, and for `sync` runs both then `health.py rebuild`, tolerating exit 3.
- An entry in `services/services.json` named `health-sync` (`everySeconds` 3600, `lowPriority`, with `HUMANWARE_DATA_ROOT` and `HUMANWARE_TIME_ZONE`), and a kept-running entry for `framework/services/withings/withings_connect.py` with the same two variables and `HUMANWARE_HEALTH_CREDENTIALS_DIR`.
- `services/withings.json` (`listen`), and a route in the web server that proxies `/withings/` to it with the prefix removed. Both belong to the private origin, which is tailnet-only.

The page lives in a service directory because a deploy restarts a kept-running job only when its own `services/<dir>` differs between builds. A change to `oauth.py`, `withings.py` or `health.py` alone does not restart the page: restart it by hand (`launchctl kickstart -k`) or change a file in `services/withings/`.

## Tests

Run with the rest of `ops/health`; the connect page's tests are in `services/withings/`. `test_apple_health.py` writes made-up documents to a temporary data root: it proves the mapping, the choice of one app's night, that a second import creates nothing, and that the document the app's encoder wrote is read; it does not prove HealthKit's own answers or that a phone has ever sent one. Fixtures are written from the providers' published API shapes and a fake transport stands in for the network. A local HTTP server exercises the retry and runs the connect page itself, which a fake Withings answers: save keys, the redirect, a state that works once and expires, the exchange, a failed exchange, the origin check and Disconnect. They prove the mapping, idempotence, the credentials file's mode and atomic write, token rotation order, and that no secret reaches a response, a log, output or state; they do not prove the live APIs still answer in these shapes or that Withings accepts the callback URL.
