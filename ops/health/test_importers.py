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


def keys(prefix, refresh=SECRETS["old"]):
    env = {f"{prefix}_CLIENT_ID": SECRETS["id"], f"{prefix}_CLIENT_SECRET": SECRETS["secret"], "HUMANWARE_TIME_ZONE": ZONE}
    if refresh:
        env[f"{prefix}_REFRESH_TOKEN"] = refresh
    return env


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


class Store:
    def __init__(self, fail=False):
        self.saved, self.fail, self.order = {}, fail, []

    def __call__(self, name, value):
        if self.fail:
            raise oauth.ProviderError("doppler exited 1")
        self.saved[name] = value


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

    def run_cli(self, provider, *argv, env, send, store, now=NOW):
        out = io.StringIO()
        status = oauth.cli(provider, list(argv), env=env, send=send, store=store, stdout=out, now=now)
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

    def sync(self, *argv, fake=None, store=None, env=None):
        fake = fake or oura_fake(self.DOCS)
        store = store or Store()
        status, result = self.run_cli(oura.Oura(), "sync", *argv, env=env or keys("OURA"), send=fake, store=store)
        return status, result, fake, store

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
        store = Store()
        fake = oura_fake(self.DOCS)
        status, result, *_ = self.sync(fake=fake, store=store)
        self.assertEqual(store.saved, {"OURA_REFRESH_TOKEN": SECRETS["new"]})
        refresh = fake.to("/oauth/token")
        self.assertEqual(len(refresh), 1)
        self.assertEqual({k: refresh[0]["form"][k] for k in ("grant_type", "refresh_token")}, {"grant_type": "refresh_token", "refresh_token": SECRETS["old"]})
        self.assertIs(fake.calls[0], refresh[0], "the token call comes first")
        self.assertNoSecrets(json.dumps(result), self.everything_on_disk())
        state = self.root / "operations/state/health/oura.json"
        self.assertEqual(oct(state.stat().st_mode & 0o777), "0o600")
        self.assertEqual(json.loads(state.read_text())["cursorDay"], "2026-03-04")

    def test_a_new_token_that_cannot_be_stored_stops_the_run_before_any_data_is_pulled(self):
        fake = oura_fake(self.DOCS)
        err = io.StringIO()
        real, sys.stderr = sys.stderr, err
        try:
            status, result, *_ = self.sync(fake=fake, store=Store(fail=True))
        finally:
            sys.stderr = real
        self.assertEqual(status, 1)
        self.assertIn("authorize again", err.getvalue())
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
        status, result = self.run_cli(oura.Oura(), "sync", env=keys("OURA", refresh=None), send=fake, store=Store())
        self.assertEqual((status, fake.calls), (oauth.NOT_AUTHORIZED, []))
        status, _ = self.run_cli(oura.Oura(), "sync", env={"OURA_REFRESH_TOKEN": "x", "HUMANWARE_TIME_ZONE": ZONE}, send=fake, store=Store())
        self.assertEqual((status, fake.calls), (1, []), "a missing client id is a failure")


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
    def sync(self, *argv, fake=None, store=None, env=None):
        fake = fake or withings_fake(GROUPS)
        store = store or Store()
        status, result = self.run_cli(withings.Withings(), "sync", *argv, env=env or keys("WITHINGS"), send=fake, store=store)
        return status, result, fake, store

    def test_weight_composition_and_blood_pressure_arrive_in_the_right_units_and_domains(self):
        status, result, fake, store = self.sync()
        self.assertEqual(status, 0)
        self.assertEqual(store.saved, {"WITHINGS_REFRESH_TOKEN": SECRETS["new"]})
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


# Authorization, transport, storage --------------------------------------------------------------

class Authorization(Base):
    def approve(self, provider, env, answer, extra_query=None, wrong_first=False):
        store, fake, seen = Store(), Fake({"/oauth/token": answer, "/v2/oauth2": answer}), {}

        def announce(url):
            parts = urllib.parse.urlsplit(url)
            seen["url"], seen["query"] = url, dict(urllib.parse.parse_qsl(parts.query))

            def browser():
                redirect = seen["query"]["redirect_uri"]
                if wrong_first:
                    try:
                        urllib.request.urlopen(f"{redirect}?code=forged&state=wrong")
                    except urllib.error.HTTPError as error:
                        seen["wrong"] = error.code
                        error.close()
                urllib.request.urlopen(f"{redirect}?code=the-code&state={seen['query']['state']}").read()
            threading.Thread(target=browser).start()

        result = oauth.authorize(provider, env, fake, store, announce, port=0, wait=10)
        return result, store, fake, seen

    def test_oura_approval_is_caught_on_this_machine_and_the_refresh_token_is_stored(self):
        answer = {"access_token": SECRETS["access"], "refresh_token": SECRETS["new"], "expires_in": 86_400}
        result, store, fake, seen = self.approve(oura.Oura(), keys("OURA", refresh=None), answer, wrong_first=True)
        query = seen["query"]
        self.assertEqual((query["scope"], query["response_type"], query["code_challenge_method"]), ("daily workout", "code", "S256"))
        self.assertTrue(query["redirect_uri"].startswith("http://localhost:") and query["redirect_uri"].endswith("/callback"))
        self.assertEqual(seen["wrong"], 400, "a redirect with the wrong state is turned away")
        exchange = fake.to("/oauth/token")[0]["form"]
        self.assertEqual((exchange["grant_type"], exchange["code"], exchange["redirect_uri"]), ("authorization_code", "the-code", query["redirect_uri"]))
        self.assertTrue(len(exchange["code_verifier"]) >= 43, "PKCE verifier sent with the code")
        self.assertEqual(store.saved, {"OURA_REFRESH_TOKEN": SECRETS["new"]})
        self.assertEqual(result, {"provider": "oura", "authorized": True, "stored": "OURA_REFRESH_TOKEN"})
        self.assertNoSecrets(seen["url"], allow=(SECRETS["id"],))
        self.assertNoSecrets(json.dumps(result))

    def test_withings_approval_asks_for_metrics_only_and_trades_the_code_at_once(self):
        answer = {"status": 0, "body": {"userid": 1, "access_token": SECRETS["access"], "refresh_token": SECRETS["new"], "expires_in": 10_800}}
        result, store, fake, seen = self.approve(withings.Withings(), keys("WITHINGS", refresh=None), answer)
        self.assertEqual(seen["query"]["scope"], "user.metrics")
        self.assertNotIn("code_challenge", seen["query"])
        form = fake.to("/v2/oauth2")[0]["form"]
        self.assertEqual((form["action"], form["grant_type"], form["code"]), ("requesttoken", "authorization_code", "the-code"))
        self.assertEqual(store.saved, {"WITHINGS_REFRESH_TOKEN": SECRETS["new"]})

    def test_a_denied_or_missing_approval_stores_nothing(self):
        store = Store()

        def deny(url):
            query = dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(url).query))
            threading.Thread(target=lambda: urllib.request.urlopen(f"{query['redirect_uri']}?error=access_denied&state={query['state']}").read()).start()
        with self.assertRaisesRegex(oauth.ProviderError, "access_denied"):
            oauth.authorize(oura.Oura(), keys("OURA", refresh=None), Fake({}), store, deny, port=0, wait=10)
        with self.assertRaisesRegex(oauth.ProviderError, "no approval arrived"):
            oauth.authorize(oura.Oura(), keys("OURA", refresh=None), Fake({}), store, lambda url: None, port=0, wait=0.2)
        self.assertEqual(store.saved, {})


class Plumbing(Base):
    def test_a_secret_is_written_through_the_personal_login_with_the_value_on_standard_input(self):
        seen = {}

        def run(command, **kwargs):
            seen.update(command=command, **kwargs)
            return type("Done", (), {"returncode": 0})()
        env = {"HUMANWARE_HEALTH_DOPPLER_PROJECT": "p-core", "HUMANWARE_HEALTH_DOPPLER_CONFIG": "prd", "DOPPLER_TOKEN": "service-token", "HUMANWARE_DOPPLER_BIN": "/bin/doppler"}
        oauth.doppler_store("OURA_REFRESH_TOKEN", SECRETS["new"], env, run)
        self.assertEqual(seen["command"][:4], ["/bin/doppler", "secrets", "set", "OURA_REFRESH_TOKEN"])
        self.assertNotIn(SECRETS["new"], " ".join(seen["command"]))
        self.assertEqual(seen["input"], SECRETS["new"].encode())
        self.assertNotIn("DOPPLER_TOKEN", seen["env"], "the read-only service token must not override the login")
        with self.assertRaisesRegex(oauth.ProviderError, "HUMANWARE_HEALTH_DOPPLER_PROJECT"):
            oauth.doppler_store("X", "v", {}, run)
        failing = lambda command, **kw: type("Done", (), {"returncode": 1, "stderr": SECRETS["new"].encode()})()
        with self.assertRaises(oauth.ProviderError) as caught:
            oauth.doppler_store("X", SECRETS["new"], env, failing)
        self.assertNoSecrets(str(caught.exception))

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
