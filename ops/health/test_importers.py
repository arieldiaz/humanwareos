"""Tests for the Oura and Withings importers. Provider answers are fixtures written from the providers'
published API shapes; nothing here calls a provider or holds a real credential."""
from datetime import datetime
import http.server
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import threading
import unittest
import unittest.mock
import urllib.parse
import urllib.request
from zoneinfo import ZoneInfo

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import health  # noqa: E402
import oauth  # noqa: E402
import oura  # noqa: E402
import withings  # noqa: E402

ZONE = "America/New_York"
NOW = datetime(2026, 3, 4, 20, 0, tzinfo=ZoneInfo(ZONE))
SECRETS = {"id": "client-id-xyz", "secret": "client-secret-xyz", "old": "refresh-old-xyz", "new": "refresh-new-xyz", "access": "access-xyz"}
oauth.PAUSE = 0


class Fake:
    """A provider that answers from fixtures and remembers every call, in order."""

    def __init__(self, routes):
        self.routes, self.calls = routes, []

    def __call__(self, method, url, *, headers=None, form=None, query=None, timeout=60):
        self.calls.append({"method": method, "url": url, "headers": headers or {}, "form": form or {}, "query": query or {}})
        for part, answer in self.routes.items():
            if url.endswith(part):
                return answer(self.calls[-1]) if callable(answer) else answer
        raise AssertionError(f"unexpected call {method} {url}")

    def to(self, part):
        return [c for c in self.calls if c["url"].endswith(part)]


# Oura -----------------------------------------------------------------------------------------

SLEEP = {"id": "s1", "type": "long_sleep", "day": "2026-03-04", "bedtime_start": "2026-03-03T23:10:00-05:00", "bedtime_end": "2026-03-04T06:50:00-05:00",
         "total_sleep_duration": 25_200, "deep_sleep_duration": 5_400, "rem_sleep_duration": 6_000, "light_sleep_duration": 13_800, "awake_time": 2_400,
         "time_in_bed": 27_600, "latency": 600, "efficiency": 91, "restless_periods": 100, "average_breath": 14.2, "lowest_heart_rate": 52,
         "average_heart_rate": 58.5, "average_hrv": 44, "low_battery_alert": False, "period": 0, "heart_rate": {"interval": 300, "items": [60, 55], "timestamp": "x"}}
NAP = {**SLEEP, "id": "s3", "type": "sleep", "day": "2026-03-04", "bedtime_start": "2026-03-04T14:00:00-05:00", "bedtime_end": "2026-03-04T14:30:00-05:00",
       "total_sleep_duration": 1_500, "efficiency": 80, "lowest_heart_rate": None, "average_heart_rate": None, "average_hrv": None}
REST = {**SLEEP, "id": "s2", "type": "rest"}
DELETED = {**SLEEP, "id": "s4", "type": "deleted"}
DAILY_SLEEP = {"id": "d1", "day": "2026-03-04", "score": 84, "timestamp": "2026-03-04T00:00:00-05:00", "contributors": {"deep_sleep": 80}}
READINESS = {"id": "r1", "day": "2026-03-04", "score": 77, "temperature_deviation": -0.2, "temperature_trend_deviation": 0.1,
             "timestamp": "2026-03-04T00:00:00-05:00", "contributors": {"hrv_balance": 70}}
ACTIVITY = {"id": "a1", "day": "2026-03-04", "score": 90, "steps": 8_000, "active_calories": 420, "total_calories": 2_500, "sedentary_time": 30_000,
            "timestamp": "2026-03-04T00:00:00-05:00", "class_5_min": "1122", "met": {"items": [1]}}
WORKOUT = {"id": "w1", "activity": "Strength Training", "day": "2026-03-04", "calories": 210.5, "distance": None, "intensity": "moderate",
           "label": None, "source": "manual", "start_datetime": "2026-03-04T17:00:00-05:00", "end_datetime": "2026-03-04T17:45:00-05:00"}


def oura_fake(docs, pages=None):
    """Oura's collections: filters by the day window asked for and pages sleep in two."""
    def answer(name):
        def respond(call):
            query = call["query"]
            assert call["headers"]["Authorization"] == f"Bearer {SECRETS['access']}"
            rows = [d for d in docs.get(name, []) if query["start_date"] <= d["day"] <= query["end_date"]]
            if name == "sleep" and len(rows) > 1:
                return {"data": rows[:1], "next_token": None} if query.get("next_token") else {"data": rows[1:], "next_token": "page2"}
            return {"data": rows, "next_token": None}
        return respond
    routes = {f"/v2/usercollection/{n}": answer(n) for n in oura.ENDPOINTS}
    routes["/oauth/token"] = {"token_type": "bearer", "access_token": SECRETS["access"], "expires_in": 86_400, "refresh_token": SECRETS["new"]}
    return Fake(routes)


class Base(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.root = Path(self.dir.name)
        os.environ["HUMANWARE_DATA_ROOT"] = self.dir.name
        self.addCleanup(os.environ.pop, "HUMANWARE_DATA_ROOT", None)
        # The credentials directory is outside the data root, as on the host.
        holder = tempfile.TemporaryDirectory()
        self.addCleanup(holder.cleanup)
        self.creds = Path(holder.name) / "health"

    def keys(self, name, refresh=SECRETS["old"]):
        """An environment pointing at a credentials directory, with the provider's file written when `refresh` is not False."""
        env = {oauth.CREDENTIALS_ENV: str(self.creds), "HUMANWARE_TIME_ZONE": ZONE}
        if refresh is not False:
            oauth.write_credentials(name, env, {"clientId": SECRETS["id"], "clientSecret": SECRETS["secret"], "refreshToken": refresh})
        return env

    def stored(self, name):
        return json.loads((self.creds / f"{name}.json").read_text())

    def run_cli(self, provider, *argv, env, send, now=NOW):
        out = io.StringIO()
        status = oauth.cli(provider, list(argv), env=env, send=send, stdout=out, now=now)
        return status, (json.loads(out.getvalue()) if out.getvalue() else None)

    def log_lines(self):
        directory = self.root / "evidence/health/events"
        return [json.loads(line) for path in sorted(directory.glob("*.jsonl")) for line in path.read_text().splitlines()] if directory.is_dir() else []

    def standing(self):
        return health.standing(self.root)[0]

    def assertNoSecrets(self, *texts, allow=()):
        for blob in texts:
            for value in (v for v in SECRETS.values() if v not in allow):
                self.assertNotIn(value, blob)

    def everything_on_disk(self):
        return "".join(p.read_bytes().decode("utf-8", errors="replace") for p in self.root.rglob("*") if p.is_file())


class OuraImport(Base):
    DOCS = {"sleep": [SLEEP, NAP, REST, DELETED], "daily_sleep": [DAILY_SLEEP], "daily_readiness": [READINESS], "daily_activity": [ACTIVITY], "workout": [WORKOUT]}

    def sync(self, *argv, fake=None, env=None):
        fake = fake or oura_fake(self.DOCS)
        env = env or self.keys("oura")
        status, result = self.run_cli(oura.Oura(), "sync", *argv, env=env, send=fake)
        return status, result, fake, env

    def test_the_first_run_takes_the_whole_history_and_maps_each_record(self):
        status, result, fake, _ = self.sync()
        self.assertEqual(status, 0)
        starts = [c["query"]["start_date"] for c in fake.to("/v2/usercollection/sleep") if "next_token" not in c["query"]]
        self.assertEqual((starts[0], len(starts)), ("2016-01-01", 42), "history in 90-day windows")
        self.assertEqual({k: result[k] for k in ("created", "revised", "unchanged", "skipped")}, {"created": 7, "revised": 0, "unchanged": 0, "skipped": 0})
        entries = {e["externalId"]: e for e in self.standing()}
        self.assertEqual(sorted(entries), ["daily_activity:a1", "daily_readiness:r1", "daily_sleep:d1", "sleep:s1", "sleep:s3", "sleep_heart:s1", "workout:w1"])
        sleep = entries["sleep:s1"]
        self.assertEqual((sleep["domain"], sleep["type"], sleep["day"], sleep["occurredAt"]), ("sleep", "period", "2026-03-04", "2026-03-03T23:10:00-05:00"))
        self.assertEqual(sleep["payload"]["totalSleepSeconds"], 25_200)
        self.assertEqual(entries["sleep_heart:s1"]["payload"], {"restingHeartRate": 52, "averageHeartRate": 58.5, "averageHrv": 44})
        self.assertEqual(entries["workout:w1"]["type"], "strength_training")
        self.assertEqual(entries["workout:w1"]["payload"]["durationSeconds"], 2_700)
        self.assertEqual(entries["daily_activity:a1"]["payload"]["steps"], 8_000)
        self.assertNotIn("class_5_min", entries["daily_activity:a1"]["payload"], "no raw series")
        night = health.sleep_night(self.standing(), "2026-03-04")
        self.assertEqual((night["totalSleepSeconds"], night["mainSleepSeconds"], night["score"], night["periods"]), (26_700, 25_200, 84, 2))
        self.assertEqual({e["source"] for e in self.standing()}, {"oura"})

    def test_a_rerun_adds_nothing_asks_only_for_recent_days_and_restates_what_changed(self):
        self.sync()
        written = self.log_lines()
        status, result, fake, _ = self.sync()
        self.assertEqual((status, result["created"], result["revised"], result["unchanged"]), (0, 0, 0, 7))
        self.assertEqual(self.log_lines(), written, "not one line was added")
        self.assertEqual(fake.to("/v2/usercollection/sleep")[0]["query"]["start_date"], "2026-02-25", "last run's day, less a week of overlap")
        self.assertEqual(len(fake.to("/v2/usercollection/sleep")), 2, "one window, in two pages")
        later = {**self.DOCS, "daily_activity": [{**ACTIVITY, "steps": 11_000}]}
        status, result, *_ = self.sync(fake=oura_fake(later))
        self.assertEqual((result["created"], result["revised"], result["unchanged"]), (0, 1, 6))
        self.assertEqual([e["payload"]["steps"] for e in self.standing() if e["externalId"] == "daily_activity:a1"], [11_000])
        self.assertEqual(len([l for l in self.log_lines() if l["externalId"] == "daily_activity:a1"]), 2, "the first count is still on file")

    def test_the_refresh_token_is_replaced_before_it_is_used_and_nothing_secret_is_kept_or_printed(self):
        fake = oura_fake(self.DOCS)
        status, result, *_ = self.sync(fake=fake)
        self.assertEqual(self.stored("oura"), {"clientId": SECRETS["id"], "clientSecret": SECRETS["secret"], "refreshToken": SECRETS["new"]})
        refresh = fake.to("/oauth/token")
        self.assertEqual(len(refresh), 1)
        self.assertEqual({k: refresh[0]["form"][k] for k in ("grant_type", "refresh_token")}, {"grant_type": "refresh_token", "refresh_token": SECRETS["old"]})
        self.assertIs(fake.calls[0], refresh[0], "the token call comes first")
        self.assertNoSecrets(json.dumps(result), self.everything_on_disk())
        self.assertEqual(oct((self.creds / "oura.json").stat().st_mode & 0o777), "0o600")
        state = self.root / "operations/state/health/oura.json"
        self.assertEqual(oct(state.stat().st_mode & 0o777), "0o600")
        self.assertEqual(json.loads(state.read_text())["cursorDay"], "2026-03-04")

    def test_a_new_token_that_cannot_be_stored_stops_the_run_before_any_data_is_pulled(self):
        fake = oura_fake(self.DOCS)
        err = io.StringIO()
        real, sys.stderr = sys.stderr, err
        try:
            with unittest.mock.patch.object(oauth, "update_credentials", side_effect=oauth.ProviderError("could not write the file")):
                status, result, *_ = self.sync(fake=fake)
        finally:
            sys.stderr = real
        self.assertEqual(status, 1)
        self.assertIn("connect it again", err.getvalue())
        self.assertNoSecrets(err.getvalue())
        self.assertEqual(len(fake.calls), 1, "only the token call was made")
        self.assertEqual(self.log_lines(), [])
        self.assertFalse((self.root / "operations/state/health/oura.json").exists())

    def test_a_record_the_log_refuses_is_skipped_and_reported_not_fatal(self):
        bad = {**ACTIVITY, "id": "a2", "day": "2026-03-03", "score": 900, "timestamp": "2026-03-03T00:00:00-05:00"}
        torn = {"id": "a3", "day": "2026-03-02"}
        status, result, *_ = self.sync(fake=oura_fake({**self.DOCS, "daily_activity": [ACTIVITY, bad, torn]}))
        self.assertEqual((status, result["created"], result["skipped"]), (0, 7, 2))
        self.assertTrue(any("a2" in line for line in result["skippedFirst"]))
        self.assertEqual(len(self.standing()), 7)

    def test_a_since_date_reaches_back_again_and_a_removed_entry_stays_removed(self):
        self.sync()
        gone = next(e for e in self.standing() if e["externalId"] == "workout:w1")
        with health.Log(self.root, ZoneInfo(ZONE), NOW) as log:
            log.remove(gone["id"])
        status, result, fake, _ = self.sync("--since", "2026-01-01")
        self.assertEqual(fake.to("/v2/usercollection/sleep")[0]["query"]["start_date"], "2026-01-01")
        self.assertEqual((result["created"], result["removed"]), (0, 1))
        self.assertNotIn("workout:w1", [e["externalId"] for e in self.standing()])

    def test_without_a_refresh_token_a_sync_says_it_is_not_authorized_and_calls_nothing(self):
        fake = oura_fake(self.DOCS)
        err = io.StringIO()
        real, sys.stderr = sys.stderr, err
        try:
            status, _ = self.run_cli(oura.Oura(), "sync", env=self.keys("oura", refresh=False), send=fake)
            self.assertEqual((status, fake.calls), (oauth.NOT_AUTHORIZED, []), "no file at all")
            env = self.keys("oura", refresh=False)
            oauth.write_credentials("oura", env, {"clientId": SECRETS["id"], "clientSecret": SECRETS["secret"]})
            status, _ = self.run_cli(oura.Oura(), "sync", env=env, send=fake)
            self.assertEqual((status, fake.calls), (oauth.NOT_AUTHORIZED, []), "keys but no refresh token yet")
            oauth.write_credentials("oura", env, {"refreshToken": "x"})
            status, _ = self.run_cli(oura.Oura(), "sync", env=env, send=fake)
            self.assertEqual((status, fake.calls), (1, []), "a missing client id is a failure")
        finally:
            sys.stderr = real
        self.assertIn("lacks clientId, clientSecret", err.getvalue())
        status, _ = self.run_cli(oura.Oura(), "sync", env={"HUMANWARE_TIME_ZONE": ZONE}, send=fake)
        self.assertEqual((status, fake.calls), (1, []), "an unset credentials directory is a failure, not 'not authorized'")


# Withings -------------------------------------------------------------------------------------

def measure(kind, value, unit):
    return {"type": kind, "value": value, "unit": unit}


GROUPS = [
    {"grpid": 1001, "attrib": 0, "date": 1_772_618_400, "category": 1, "measures": [measure(1, 80_500, -3), measure(6, 2_150, -2), measure(8, 17_300, -3), measure(76, 35_200, -3)]},
    {"grpid": 1002, "attrib": 0, "date": 1_772_622_000, "category": 1, "measures": [measure(10, 128, 0), measure(9, 84, 0), measure(11, 62, 0)]},
    {"grpid": 1003, "attrib": 0, "date": 1_772_622_240, "category": 1, "measures": [measure(10, 122, 0), measure(9, 80, 0), measure(11, 60, 0)]},
    {"grpid": 1004, "attrib": 0, "date": 1_772_622_780, "category": 1, "measures": [measure(10, 118, 0), measure(9, 78, 0)]},
    {"grpid": 1005, "attrib": 1, "date": 1_772_600_000, "category": 1, "measures": [measure(1, 55_000, -3)]},
    {"grpid": 1006, "attrib": 0, "date": 1_772_500_000, "category": 1, "measures": [measure(11, 70, 0)]},
]


def withings_fake(groups, updatetime=1_772_650_000, per_page=None):
    def getmeas(call):
        form = call["form"]
        assert call["headers"]["Authorization"] == f"Bearer {SECRETS['access']}"
        offset = int(form.get("offset", 0))
        size = per_page or len(groups)
        page = groups[offset:offset + size]
        more = offset + size < len(groups)
        return {"status": 0, "body": {"updatetime": updatetime, "timezone": "America/New_York", "measuregrps": page, "more": 1 if more else 0, "offset": offset + size if more else 0}}
    token = {"status": 0, "body": {"userid": 1, "access_token": SECRETS["access"], "refresh_token": SECRETS["new"], "expires_in": 10_800, "scope": "user.metrics", "token_type": "Bearer"}}
    return Fake({"/v2/oauth2": token, "/measure": getmeas})


class WithingsImport(Base):
    def sync(self, *argv, fake=None, env=None):
        fake = fake or withings_fake(GROUPS)
        env = env or self.keys("withings")
        status, result = self.run_cli(withings.Withings(), "sync", *argv, env=env, send=fake)
        return status, result, fake, env

    def test_weight_composition_and_blood_pressure_arrive_in_the_right_units_and_domains(self):
        status, result, fake, _ = self.sync()
        self.assertEqual(status, 0)
        self.assertEqual(self.stored("withings")["refreshToken"], SECRETS["new"])
        token = fake.to("/v2/oauth2")[0]["form"]
        self.assertEqual({k: token[k] for k in ("action", "grant_type", "refresh_token")}, {"action": "requesttoken", "grant_type": "refresh_token", "refresh_token": SECRETS["old"]})
        meas = fake.to("/measure")[0]["form"]
        self.assertEqual((meas["action"], meas["startdate"], meas["category"]), ("getmeas", 0, 1), "everything the first time")
        entries = {e["externalId"]: e for e in self.standing()}
        self.assertEqual(sorted(entries), ["1001:composition", "1001:weight", "1002:bp", "1003:bp", "1004:bp", "1006:pulse"])
        self.assertEqual(entries["1001:weight"]["payload"]["weightKg"], 80.5)
        self.assertEqual(entries["1001:composition"]["payload"], {"fatRatioPct": 21.5, "fatMassKg": 17.3, "muscleMassKg": 35.2})
        self.assertEqual((entries["1002:bp"]["payload"]["systolic"], entries["1002:bp"]["payload"]["diastolic"], entries["1002:bp"]["payload"]["pulseBpm"]), (128, 84, 62))
        self.assertEqual(entries["1006:pulse"]["domain"], "heart")
        self.assertEqual(entries["1001:weight"]["occurredAt"], "2026-03-04T05:00:00-05:00")
        self.assertEqual(result["skipped"], 1)
        self.assertIn("1005", result["skippedFirst"][0])
        self.assertNotIn("1005:weight", entries, "an ambiguous reading on a shared scale is not the owner's weight")
        sessions = health.bp_sessions(self.standing())
        self.assertEqual([(s["readings"], s["systolic"], s["diastolic"]) for s in sessions], [(3, 122.7, 80.7)], "three readings within ten minutes of each other")

    def test_a_rerun_adds_nothing_and_asks_only_for_what_changed_since_the_last_update(self):
        self.sync()
        written = self.log_lines()
        status, result, fake, _ = self.sync()
        self.assertEqual((status, result["created"], result["unchanged"]), (0, 0, 6))
        self.assertEqual(self.log_lines(), written)
        meas = fake.to("/measure")[0]["form"]
        self.assertEqual((meas["lastupdate"], "startdate" in meas), (1_772_650_000 - 86_400, False))
        corrected = [{**GROUPS[0], "measures": [measure(1, 80_900, -3)]}] + GROUPS[1:4]
        status, result, *_ = self.sync(fake=withings_fake(corrected))
        self.assertEqual((result["revised"], result["created"]), (1, 0), "a corrected group is restated; its composition stays")
        self.assertEqual(next(e for e in self.standing() if e["externalId"] == "1001:weight")["payload"]["weightKg"], 80.9)

    def test_more_pages_are_followed(self):
        status, result, fake, _ = self.sync(fake=withings_fake(GROUPS, per_page=2))
        self.assertEqual((status, result["created"], len(fake.to("/measure"))), (0, 6, 3))
        self.assertEqual([c["form"].get("offset") for c in fake.to("/measure")], [None, 2, 4])

    def test_a_failure_status_in_a_200_answer_is_a_failure_and_leaks_nothing(self):
        fake = Fake({"/v2/oauth2": {"status": 401, "error": "invalid_token refresh-old-xyz"}})
        err = io.StringIO()
        real, sys.stderr = sys.stderr, err
        try:
            status, *_ = self.sync(fake=fake)
        finally:
            sys.stderr = real
        self.assertEqual(status, 1)
        self.assertIn("withings status 401", err.getvalue())
        self.assertNoSecrets(err.getvalue())


# Transport and storage ---------------------------------------------------------------------------

class CredentialFile(Base):
    def test_the_file_is_private_whole_and_in_its_own_private_directory(self):
        env = self.keys("withings")
        self.assertEqual(oct(self.creds.stat().st_mode & 0o777), "0o700")
        self.assertEqual(oct((self.creds / "withings.json").stat().st_mode & 0o777), "0o600")
        self.assertEqual(self.stored("withings"), {"clientId": SECRETS["id"], "clientSecret": SECRETS["secret"], "refreshToken": SECRETS["old"]})
        self.assertEqual(sorted(p.name for p in self.creds.iterdir()), ["withings.json"], "no temp file or lock file is left beside it")
        self.assertEqual(oauth.load_credentials("withings", env)["refreshToken"], SECRETS["old"])
        self.assertEqual(oauth.load_credentials("oura", env), {}, "a provider with no file has nothing stored")

    def test_a_write_that_fails_leaves_the_old_file_whole_and_no_temp_file(self):
        env = self.keys("withings")
        with unittest.mock.patch.object(oauth.os, "replace", side_effect=OSError("disk full")):
            with self.assertRaisesRegex(oauth.ProviderError, "could not write the withings credentials file"):
                oauth.update_credentials("withings", env, refreshToken=SECRETS["new"])
        self.assertEqual(self.stored("withings")["refreshToken"], SECRETS["old"])
        self.assertEqual(sorted(p.name for p in self.creds.iterdir()), ["withings.json"])

    def test_an_update_keeps_the_other_fields_and_writers_take_turns(self):
        env = self.keys("withings")
        threads = [threading.Thread(target=lambda: [oauth.update_credentials("withings", env, refreshToken=f"token-{i}") for i in range(30)]) for _ in range(4)]
        threads.append(threading.Thread(target=lambda: [oauth.update_credentials("withings", env, clientId=f"id-{i}") for i in range(30)]))
        [t.start() for t in threads]
        [t.join() for t in threads]
        stored = self.stored("withings")
        self.assertEqual((stored["clientId"], stored["clientSecret"]), ("id-29", SECRETS["secret"]))
        self.assertTrue(stored["refreshToken"].startswith("token-"))

    def test_delete_removes_the_file_and_says_whether_there_was_one(self):
        env = self.keys("withings")
        self.assertTrue(oauth.delete_credentials("withings", env))
        self.assertFalse((self.creds / "withings.json").exists())
        self.assertFalse(oauth.delete_credentials("withings", env))

    def test_an_unreadable_file_is_named_without_its_content(self):
        env = self.keys("withings", refresh=False)
        self.creds.mkdir(mode=0o700, parents=True)
        (self.creds / "withings.json").write_text("[\"" + SECRETS["secret"])
        with self.assertRaises(oauth.ProviderError) as caught:
            oauth.load_credentials("withings", env)
        self.assertNoSecrets(str(caught.exception))
        with self.assertRaisesRegex(oauth.ProviderError, "HUMANWARE_HEALTH_CREDENTIALS_DIR"):
            oauth.load_credentials("withings", {})

    def test_the_new_refresh_token_is_stored_before_the_new_access_token_is_used(self):
        seen = {}

        def getmeas(call):
            seen["stored_when_data_was_asked_for"] = self.stored("withings")["refreshToken"]
            return {"status": 0, "body": {"updatetime": 1_772_650_000, "measuregrps": [], "more": 0}}
        fake = withings_fake([])
        fake.routes["/measure"] = getmeas
        status, *_ = self.run_cli(withings.Withings(), "sync", env=self.keys("withings"), send=fake)
        self.assertEqual((status, seen["stored_when_data_was_asked_for"]), (0, SECRETS["new"]))

    def test_withings_without_a_stored_refresh_token_is_not_authorized_yet(self):
        fake = withings_fake(GROUPS)
        err = io.StringIO()
        real, sys.stderr = sys.stderr, err
        try:
            status, _ = self.run_cli(withings.Withings(), "sync", env=self.keys("withings", refresh=False), send=fake)
        finally:
            sys.stderr = real
        self.assertEqual((status, fake.calls), (oauth.NOT_AUTHORIZED, []))
        self.assertIn("not authorized yet", err.getvalue())

    def test_a_sync_leaves_its_counts_beside_its_time_and_no_secret(self):
        env = self.keys("withings")
        status, result = self.run_cli(withings.Withings(), "sync", env=env, send=withings_fake(GROUPS))
        state = json.loads((self.root / "operations/state/health/withings.json").read_text())
        self.assertEqual(state["lastCounts"], {"fetched": 6, "created": 6, "revised": 0, "unchanged": 0, "removed": 0, "skipped": 1})
        self.assertEqual(state["lastSuccessAt"], "2026-03-04T20:00:00-05:00")
        self.assertNoSecrets(json.dumps(state), self.everything_on_disk())


class Plumbing(Base):
    def test_the_http_transport_waits_out_a_rate_limit_and_names_a_failure_without_its_body(self):
        hits = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                hits.append((self.path, self.headers.get("User-Agent")))
                if self.path.startswith("/limited") and len(hits) == 1:
                    self.send_response(429)
                    self.send_header("Retry-After", "0")
                    self.end_headers()
                    return
                code = 400 if self.path.startswith("/bad") else 200
                self.send_response(code)
                self.end_headers()
                self.wfile.write(json.dumps({"error": "invalid_grant", "access_token": SECRETS["access"]} if code == 400 else {"ok": True}).encode())

            def log_message(self, *_):
                pass

        server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        self.addCleanup(server.server_close)
        threading.Thread(target=lambda: [server.handle_request() for _ in range(3)], daemon=True).start()
        base = f"http://127.0.0.1:{server.server_address[1]}"
        self.assertEqual(oauth.transport("GET", f"{base}/limited", query={"a": "1"}), {"ok": True})
        self.assertEqual(hits[0], ("/limited?a=1", oauth.USER_AGENT))
        with self.assertRaises(oauth.ProviderError) as caught:
            oauth.transport("GET", f"{base}/bad")
        self.assertIn("HTTP 400 invalid_grant", str(caught.exception))
        self.assertNoSecrets(str(caught.exception))


if __name__ == "__main__":
    unittest.main()
