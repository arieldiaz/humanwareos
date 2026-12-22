# Apple Health, Oura and Withings importers

`apple_health.py`, `oura.py` and `withings.py` pull the owner's data into the [health event log](README.md) with no model in the loop: plain code. Oura and Withings are run by the host on a schedule, and `oauth.py` holds what they share. Apple Health needs no credential at all and is run by capture intake whenever the phone sends a document. Standard library only.

| Provider | Brings in | Events |
| --- | --- | --- |
| Apple Health | whatever the owner's devices write to it: energy burned and steps, sleep, weight, body fat, blood pressure, workouts | `activity` (`daily`), `sleep` (`period`), `weight`, `body_measurement` (`composition`), `blood_pressure`, `workout` (`session`) |
| Oura | sleep periods, daily sleep score, daily readiness, daily activity, workouts | `sleep` (`period`, `score`), `heart` (`sleep_summary`: lowest and average heart rate and HRV from the sleep record, no raw stream), `readiness`, `activity`, `workout` |
| Withings | weight, body composition, blood pressure (and a pulse-only reading) | `weight`, `body_measurement`, `blood_pressure`, `heart` |

Every Oura and Withings event is written with `source` `oura` or `withings` and the provider's own id as `externalId`, so a re-run creates no duplicates; a record the provider changed afterwards (a day's steps, a corrected weight) is restated, and one the owner removed stays removed. A record the log refuses (a number out of range) or cannot read is skipped and counted in the run's output; the run still succeeds. Withings groups marked as possibly another person's on a shared device are skipped and reported. A record deleted at the provider is not removed here.

## Apple Health

Apple Health already collects what the owner's devices write (Oura sleep, Withings weight, OMRON blood pressure, Apple Watch workouts and energy), so one iOS read permission replaces three vendor integrations. The iPhone app reads the last 14 days with read-only HealthKit and queues one JSON document as an ordinary capture, `file` with context `health`; [capture intake](../../services/voice-intake/README.md) stores it as evidence like any capture and runs the importer on the stored file. No endpoint, token or secret is involved, and no agent or model sees it.

```sh
python3 ops/health/apple_health.py --tz <zone> import <document.json>
```

Output is one JSON line of counts (`read`, `created`, `revised`, `unchanged`, `removed`, `skipped`). Exit 0 succeeded, 1 failed (message on standard error, never a value from the document). On success it records `operations/state/health/apple_health.json`, holding only when it last ran; the [dashboard](../dashboard/README.md) reads that file's existence to say Apple Health is connected before any data arrives. Records the log refuses or cannot read are skipped and counted; the run still succeeds. The document is `schema` `humanware.apple-health/1`; `apple-health.fixture.json` is one exactly as the app encodes it, and the app's tests and this importer's tests both read it.

The app sends what HealthKit gave it and nothing computed, and every sum is here. Each event's payload names the app or device that wrote the sample (`via`); a daily sum has no single writer (HealthKit has already counted each moment once), so it says `Apple Health`. Every event is keyed by a stable id, so a document sent again changes nothing and a changed day is restated.

| Document | Event |
| --- | --- |
| `days`: active and resting energy (kcal), steps | `activity` `daily`, `externalId` `activity:<day>`, `day` as the phone's calendar made it, `activeCalories`, `restingCalories`, `steps`, and `totalCalories` only when both active and resting are known (resting energy is never invented). A day with neither active energy nor steps is skipped. |
| `weights` | `weight` `weigh_in`, `weightKg`, `weight:<sample UUID>` |
| `bodyFat` (a fraction) | `body_measurement` `composition`, `fatRatioPct` in percent, `body_fat:<sample UUID>` |
| `bloodPressure` | `blood_pressure` `reading`, `systolic`, `diastolic`, `bp:<correlation UUID>` |
| `sleep` (stage intervals) | one `sleep` `period` per night, `sleepType` `long_sleep`, `externalId` `sleep:<day>`, `day` the local day the sleep ended: asleep, deep, REM, light (core), awake and in-bed seconds, each with overlaps counted once. |
| `workouts` | `workout` `session`, `activity`, `durationSeconds`, `calories` (active energy), `distanceMeters`, `workout:<UUID>` |

**Sleep.** Each app's intervals are grouped into sleeps (a gap over two hours starts another), each ending on a local day. Per day the app with the most time asleep names the night, and its numbers stand; apps are never added together, and a nap on the same day is not added to the night. Deep, REM and light are written only when the app gave stages, and awake only when it gave awake intervals. A night that ended before the document's `fromDay` is skipped, because the window may have cut it. If Apple Health holds only in-bed time for a night, no sleep is written.

**Alongside the others.** Sleep is counted once whichever sources wrote the night (`sleep_night` keeps the source with the most sleep). The same weigh-in or workout that Withings or Oura also imported is a second entry from another source; the dashboard shows the latest weight and lists each workout, so running both Oura or Withings and Apple Health lists a workout twice. Turn one off rather than expect them to be matched.

## Commands

```sh
python3 ops/health/oura.py --tz <zone> sync [--since YYYY-MM-DD]
python3 ops/health/oura.py --tz <zone> auth
python3 ops/health/withings.py --tz <zone> sync [--since YYYY-MM-DD]
python3 ops/health/withings.py --tz <zone> auth
```

`sync` pulls everything the first time and afterwards what changed since the last good run with a safety overlap (a week for Oura, whose ring syncs late; a day for Withings). `--since` reaches back again. Sync state is `operations/state/health/<provider>.json` (a cursor, no secrets); losing it only repeats a backfill. A run holds a lock per provider. Output is one JSON line of counts. Exit 0 succeeded, 1 failed (message on standard error, never a secret), 3 not authorized yet.

## Credentials

Resolved only through the instance secret manager, as for `STRAVA_*`: the instance's run script hydrates them with `ops/openclaw/runtime/secret-env-exec.sh` and execs the importer. Proposed keys, scope `core`:

| Key | Holds |
| --- | --- |
| `OURA_CLIENT_ID`, `OURA_CLIENT_SECRET` | the app the owner registers with Oura |
| `OURA_REFRESH_TOKEN` | written by `auth`, replaced on every sync |
| `WITHINGS_CLIENT_ID`, `WITHINGS_CLIENT_SECRET` | the app the owner registers with Withings |
| `WITHINGS_REFRESH_TOKEN` | written by `auth`, replaced on every sync |

Both providers rotate the refresh token (see below), so a sync must write the new one back. Strava's does not rotate and needs no write. The write follows how the ingest service stores user tokens: the host's personal `doppler` login, `doppler secrets set <KEY>` with the value on standard input and `DOPPLER_TOKEN` removed from the environment (the per-service tokens are read-only), to the project and config named by `HUMANWARE_HEALTH_DOPPLER_PROJECT` and `HUMANWARE_HEALTH_DOPPLER_CONFIG`. Those two are the same project and config the run script reads the keys from. The new token is stored before the new access token is used. If it cannot be stored (three tries) the run stops before pulling anything and says to run `auth` again; for Oura the old token is already spent, for Withings it stays valid a few hours. Access tokens are never stored.

## What the providers' current documentation says

Read on 2026-12-13.

- **Oura API v2.** Authentication is OAuth2 only; the authentication page documents no personal access tokens. Authorize `https://cloud.ouraring.com/oauth/authorize`, token `https://api.ouraring.com/oauth/token`. The refresh token is single-use: every refresh returns a new pair and invalidates the old. PKCE (S256) is recommended and used. A non-empty `User-Agent` is required. The redirect URI must exactly match one registered on the app. Scopes asked for: `daily` and `workout`.
- **Withings.** OAuth2 authorization code flow, scope `user.metrics`. Authorize `https://account.withings.com/oauth2_user/authorize2`, token `POST https://wbsapi.withings.net/v2/oauth2` with `action=requesttoken`, using the client secret in the body (signing is the alternative). The authorization code lives 30 seconds. The access token lasts 3 hours, the refresh token 1 year. Every refresh returns a new refresh token and the old one expires 8 hours after the new one is issued or once the new access token is used. The `redirect_uri` must be set as a Callback URL on the app (several may be listed, separated by commas) and match it. Withings' own sample registers `http://localhost:5000/get_token`; the pages I could read do not say whether https is required, so whether the dashboard accepts the `http://localhost` callback below is unverified until it is entered.

## One-time authorization

The redirect is `http://localhost:8765/callback`. `auth` listens there on the host for one request, checks the state, trades the code at once (so Withings' 30 seconds are not a problem), stores the refresh token, and prints nothing secret. The owner's only steps are registering the app and approving access.

**Oura**

1. Signed in to Oura, open <https://cloud.ouraring.com/oauth/applications> and create an application. Redirect URI: `http://localhost:8765/callback`. Scopes: `daily` and `workout` only. Fill the remaining required fields (name, contact email) as you like.
2. Copy the client id and client secret into the secret manager, scope `core`, as `OURA_CLIENT_ID` and `OURA_CLIENT_SECRET`.
3. On the host, run the instance's `run.sh oura auth`. It prints a URL and tries to open it. Open it in a browser on the host, sign in, and allow access. The page then says authorized.
4. Run `run.sh oura sync` once to backfill, or wait for the hourly run.

**Withings**

1. Signed in at <https://developer.withings.com/dashboard/>, create an application (the free public data API). Callback URL: `http://localhost:8765/callback`. Copy the client id and client secret.
2. Put them in the secret manager, scope `core`, as `WITHINGS_CLIENT_ID` and `WITHINGS_CLIENT_SECRET`.
3. On the host, run `run.sh withings auth`, open the URL it prints in a browser on the host, sign in with the Withings account that has the scale or cuff, and allow access to health measurements.
4. Run `run.sh withings sync`.

If the browser is on another machine, first run `ssh -L 8765:127.0.0.1:8765 <host>` from it so the redirect reaches the host, then open the URL there. If either dashboard refuses an `http://localhost` callback, the redirect moves to an https URL on the instance's private domain, which needs a route there.

## What the instance supplies

The framework ships the code; the instance schedules it, as it does for the other jobs.

- `services/health/run.sh` in the instance, in the style of `services/reviews/run.sh`:

```sh
#!/bin/sh
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
RUNTIME_ROOT="${HUMANWARE_RUNTIME_ROOT:-$(cd "$HERE/../../.." && pwd)}"
export HUMANWARE_DOPPLER_ENV_FILE="${HUMANWARE_DOPPLER_ENV_FILE:-<the instance bootstrap file>}"
EXEC="$RUNTIME_ROOT/framework/ops/openclaw/runtime/secret-env-exec.sh"
HEALTH="$RUNTIME_ROOT/framework/ops/health"
run() {
  provider=$1; shift
  upper=$(printf '%s' "$provider" | tr '[:lower:]' '[:upper:]')
  "$EXEC" "${upper}_CLIENT_ID=core/${upper}_CLIENT_ID" "${upper}_CLIENT_SECRET=core/${upper}_CLIENT_SECRET" \
    "${upper}_REFRESH_TOKEN?=core/${upper}_REFRESH_TOKEN" -- /usr/bin/python3 "$HEALTH/$provider.py" "$@"
}
case "${1:-}" in
  oura|withings) provider=$1; shift; run "$provider" "$@" ;;
  sync)
    status=0
    for provider in oura withings; do
      run "$provider" sync || [ "$?" -eq 3 ] || status=1
    done
    /usr/bin/python3 "$HEALTH/health.py" rebuild >/dev/null || status=1
    exit $status ;;
  *) echo "usage: run.sh oura|withings sync|auth | run.sh sync" >&2; exit 64 ;;
esac
```

- An entry in `services/services.json`: name `health-sync`, `source` `health`, command `["/bin/sh", "{runtime}/config/services/health/run.sh", "sync"]`, trigger `{"everySeconds": 3600}`, `lowPriority` true, environment `HUMANWARE_DATA_ROOT` `{dataRoot}`, `HUMANWARE_TIME_ZONE`, `HUMANWARE_HEALTH_DOPPLER_PROJECT`, `HUMANWARE_HEALTH_DOPPLER_CONFIG`, and `PATH` including the Doppler binary's directory, and logs under the host's log directory.
- The six keys registered in the credential-posture register.

## Tests

Run with the rest of `ops/health`. `test_apple_health.py` writes made-up documents to a temporary data root: it proves the mapping, the choice of one app's night, that a second import creates nothing, and that the document the app's encoder wrote is read; it does not prove HealthKit's own answers or that a phone has ever sent one. Fixtures are written from the providers' published API shapes, a fake transport stands in for the network, and a local HTTP server exercises the retry and the redirect listener. They prove the mapping, idempotence, token rotation order, and that no secret reaches output, state or log; they do not prove the live APIs still answer in these shapes.
