"""Tests for the health event log. Made-up events only; nothing here is anyone's body."""
from datetime import date, datetime
from unittest.mock import patch
import io
import json
import os
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest
from zoneinfo import ZoneInfo

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent / "meals"))
import health  # noqa: E402
import meals  # noqa: E402

ZONE = "America/New_York"
NOW = datetime(2026, 3, 4, 20, 0, tzinfo=ZoneInfo(ZONE))


def weigh(at, kg, external, **more):
    return {"domain": "weight", "type": "weigh_in", "occurredAt": at, "source": "scale", "externalId": external, "payload": {"weightKg": kg}, **more}


def pressure(at, systolic, diastolic, external, **payload):
    return {"domain": "blood_pressure", "type": "reading", "occurredAt": at, "source": "cuff", "externalId": external,
            "payload": {"systolic": systolic, "diastolic": diastolic, **payload}}


def meal(at, title, kcal, external=None, **more):
    return {"domain": "food", "type": "meal", "occurredAt": at, "source": "meals", "externalId": external,
            "payload": {"title": title, "items": [{"name": title, "kcal": kcal, "proteinG": 10, "carbsG": 20.04, "fatG": 5}]}, **more}


class HealthLog(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.root = Path(self.dir.name)
        os.environ["HUMANWARE_DATA_ROOT"] = self.dir.name
        self.addCleanup(os.environ.pop, "HUMANWARE_DATA_ROOT", None)

    def run_tool(self, *argv, body=None, code=0, now=NOW):
        out = io.StringIO()
        status = health.main(["--tz", ZONE, *argv], stdin=io.StringIO(json.dumps(body) if body is not None else ""), stdout=out, now=now)
        self.assertEqual(status, code, out.getvalue())
        return json.loads(out.getvalue()) if status == 0 else None

    def lines(self, name="2026-03.jsonl", directory="health"):
        return (self.root / "evidence" / directory / "events" / name).read_text().splitlines()

    def test_an_event_is_filed_under_the_owners_local_day_in_one_private_log(self):
        result = self.run_tool("add", body=weigh("2026-03-05T00:30:00Z", 80.5, "w1"))
        entry = result["entry"]
        self.assertEqual(result["status"], "created")
        self.assertRegex(entry["id"], r"^weight-[0-9a-f]{10}$")
        self.assertEqual((entry["occurredAt"], entry["day"]), ("2026-03-04T19:30:00-05:00", "2026-03-04"), "evening in New York is still the 4th")
        self.assertEqual(set(entry), {"schemaVersion", "event", "id", "recordedAt", "occurredAt", "day", "domain", "type",
                                      "source", "externalId", "payload", "privacy", "note"})
        self.assertEqual((entry["event"], entry["privacy"], entry["note"]), ("logged", "normal", None))
        path = self.root / "evidence/health/events/2026-03.jsonl"
        self.assertEqual(oct(path.stat().st_mode & 0o777), "0o600")
        self.assertEqual(len(path.read_text().splitlines()), 1)

    def test_a_second_write_from_the_same_source_id_is_a_no_op_that_names_the_entry(self):
        first = self.run_tool("add", body=weigh("2026-03-04T08:00:00-05:00", 80.5, "w1"))["entry"]
        again = self.run_tool("add", body=weigh("2026-03-04T08:00:00-05:00", 99, "w1"))
        self.assertEqual((again["status"], again["entry"]["id"]), ("exists", first["id"]))
        self.assertEqual(again["entry"]["payload"]["weightKg"], 80.5)
        self.assertEqual(len(self.lines()), 1, "nothing was written")
        other = self.run_tool("add", body={**weigh("2026-03-04T08:00:00-05:00", 80.5, "w1"), "source": "other-scale"})
        self.assertEqual(other["status"], "created", "the id is the provider's, so another provider may reuse it")

    def test_corrections_are_new_lines_and_a_removal_leaves_no_trace_in_views(self):
        entry = self.run_tool("add", body=weigh("2026-03-04T08:00:00-05:00", 80.5, "w1"))["entry"]
        revised = self.run_tool("revise", entry["id"], body={"payload": {"weightKg": 81.0}, "note": "after a run"})
        self.assertEqual((revised["status"], revised["entry"]["event"], revised["entry"]["id"]), ("revised", "revised", entry["id"]))
        self.assertEqual(revised["entry"]["externalId"], "w1", "where it came from carries over")
        repeated = self.run_tool("revise", entry["id"], body={"payload": {"weightKg": 81.0}, "note": "after a run"})
        self.assertEqual(repeated["status"], "exists")
        self.assertEqual(len(self.lines()), 2, "an identical correction writes no second revision")
        self.assertEqual(self.run_tool("day", "2026-03-04")["weight"][0]["weightKg"], 81.0)
        self.run_tool("revise", entry["id"], body={"domain": "sleep"}, code=2)
        self.run_tool("remove", entry["id"])
        self.run_tool("remove", entry["id"], code=2)
        self.assertEqual(self.run_tool("day", "2026-03-04")["count"], 0)
        self.assertEqual([json.loads(line)["event"] for line in self.lines()], ["logged", "revised", "removed"])

    def test_a_revision_limited_to_a_source_cannot_reach_another_sources_entry(self):
        mine = self.run_tool("add", body=weigh("2026-03-04T08:00:00-05:00", 80.5, "w1"))["entry"]
        theirs = self.run_tool("add", body={**weigh("2026-03-04T09:00:00-05:00", 70, "w2"), "source": "ring"})["entry"]
        self.run_tool("revise", theirs["id"], "--source", "scale", body={"note": "mine now"}, code=2)
        self.run_tool("revise", "weight-0000000000", "--source", "scale", body={"note": "x"}, code=2)
        self.assertEqual(self.run_tool("revise", mine["id"], "--source", "scale", body={"note": "ok"})["status"], "revised")
        self.assertEqual(len(self.lines()), 3, "the refused revisions wrote nothing")

    def test_only_what_protects_arithmetic_is_validated(self):
        ok = {"domain": "sleep", "type": "period", "occurredAt": "2026-03-04T01:00:00-05:00", "source": "ring",
              "payload": {"totalSleepSeconds": 25_000, "somethingNew": {"nested": [1, 2]}, "stage": "rem"}}
        self.assertEqual(self.run_tool("add", body=ok)["entry"]["payload"]["somethingNew"], {"nested": [1, 2]})
        bad = [
            {**ok, "domain": "mood"},
            {**ok, "payload": {"totalSleepSeconds": "25000"}},
            {**ok, "payload": {"totalSleepSeconds": -1}},
            {**ok, "payload": {"efficiency": 120}},
            {**ok, "payload": {"totalSleepSeconds": float("nan")}},
            {**ok, "payload": []},
            {**ok, "privacy": "secret"},
            {**ok, "source": "My Ring"},
            {**ok, "type": ""},
            {**ok, "occurredAt": "2026-03-05T09:00:00-05:00"},
            {**ok, "occurredAt": "last night"},
            {**ok, "extra": 1},
            weigh("2026-03-04T08:00:00-05:00", 0, "z"),
            {**weigh("2026-03-04T08:00:00-05:00", 80, "z"), "payload": {}},
            pressure("2026-03-04T08:00:00-05:00", 120, "eighty", "b"),
            {**pressure("2026-03-04T08:00:00-05:00", 120, 80, "b"), "payload": {"systolic": 120}},
            {**meal("2026-03-04T08:00:00-05:00", "Toast", 100), "payload": {"title": "Toast", "items": []}},
            {**meal("2026-03-04T08:00:00-05:00", "Toast", 100), "payload": {"items": [{"name": "Toast", "kcal": -1}]}},
            {**meal("2026-03-04T08:00:00-05:00", "Toast", 100), "payload": {"items": [{"name": "Toast", "kcal": "100"}]}},
        ]
        for body in bad:
            self.run_tool("add", body=body, code=2)
        self.assertEqual(len(self.lines()), 1, "refusals wrote nothing")
        self.assertEqual(health.main(["--tz", ZONE, "add"], stdout=io.StringIO(), stdin=io.StringIO("not json")), 2)

    def test_private_events_are_absent_from_every_default_read(self):
        self.run_tool("add", body=weigh("2026-03-04T08:00:00-05:00", 80.5, "w1"))
        self.run_tool("add", body={**weigh("2026-03-04T09:00:00-05:00", 99.9, "w2"), "privacy": "private"})
        self.run_tool("add", body={"domain": "private", "type": "journal", "occurredAt": "2026-03-04T10:00:00-05:00", "source": "owner", "payload": {"text": "secret"}})
        self.run_tool("add", body={**meal("2026-03-04T12:00:00-05:00", "Private snack", 500), "privacy": "private"})
        self.assertEqual(self.run_tool("add", body={"domain": "private", "type": "x", "occurredAt": "2026-03-04T10:00:00-05:00", "source": "owner"})["entry"]["privacy"], "private")
        day = self.run_tool("day", "2026-03-04")
        self.assertEqual((day["count"], [w["weightKg"] for w in day["weight"]], day["food"]["count"]), (1, [80.5], 0))
        self.assertNotIn("secret", json.dumps(day))
        self.assertEqual(self.run_tool("range", "2026-03-04", "2026-03-04")["days"][0]["count"], 1)
        self.assertEqual(self.run_tool("query", "--domain", "private")["count"], 0)
        self.assertEqual(self.run_tool("query")["count"], 1)
        shown = self.run_tool("day", "2026-03-04", "--include-private")
        self.assertEqual((shown["count"], shown["food"]["totals"]["kcal"]), (5, 500.0))
        self.assertEqual(self.run_tool("query", "--domain", "private", "--include-private")["count"], 2)
        self.run_tool("rebuild")
        rows = self.run_tool("sql", "SELECT domain, privacy FROM events")["rows"]
        self.assertEqual(rows, [{"domain": "weight", "privacy": "normal"}], "private entries are never indexed")
        meal_day = meals.main(["--tz", ZONE, "day", "2026-03-04"], stdout=(out := io.StringIO()), now=NOW)
        self.assertEqual((meal_day, json.loads(out.getvalue())["count"]), (0, 0), "the meal front end hides them too")

    def test_index_follows_meal_writes_and_a_failed_refresh_is_not_a_failed_capture(self):
        body = meal("2026-03-04T12:00:00-05:00", "Lunch", 400, "a")
        entry = self.run_tool("add", body=body)["entry"]
        self.assertEqual(self.run_tool("add", body=body)["status"], "exists")
        self.assertEqual(self.run_tool("food-period", "day")["days"][0]["entryIds"], [entry["id"]])
        self.run_tool("revise", entry["id"], body={"occurredAt": "2026-03-03T12:00:00-05:00"})
        self.assertIsNone(self.run_tool("food-period", "day")["totals"])
        self.assertEqual(self.run_tool("food-period", "week")["days"][1]["entryIds"], [entry["id"]])
        self.run_tool("revise", entry["id"], body={"privacy": "private"})
        self.assertEqual(self.run_tool("food-period", "week")["daysLogged"], 0)
        self.run_tool("revise", entry["id"], body={"privacy": "normal"})
        with patch.object(health, "_rebuild_locked", side_effect=sqlite3.OperationalError("disk full")):
            self.run_tool("remove", entry["id"])
        self.assertIn("stale", self.run_tool("sql", "SELECT 1"))
        self.run_tool("food-period", "week", code=2)
        self.assertFalse(self.run_tool("day", "yesterday")["entries"])
        self.run_tool("rebuild")
        self.assertEqual(self.run_tool("food-period", "week")["daysLogged"], 0)

    def test_food_coverage_optional_nutrients_and_official_start(self):
        monday = meal("2026-03-02T12:00:00-05:00", "Test", 999)
        tuesday = meal("2026-03-04T03:00:00Z", "Drink", 0)
        tuesday["payload"]["items"][0]["waterMl"] = 120
        with patch.object(health, "_rebuild_locked", wraps=health._rebuild_locked) as refresh:
            with health.Log(self.root, ZoneInfo(ZONE), NOW) as log:
                for row in [monday, tuesday, meal("2026-03-04T12:00:00-05:00", "A", 310),
                            meal("2026-03-04T13:00:00-05:00", "B", 90)]:
                    log.add(row)
            refresh.assert_called_once()
        week = self.run_tool("food-period", "week", "--tracking-start", "2026-03-03")
        self.assertEqual([d["state"] for d in week["days"]], ["beforeTracking", "logged", "logged"] + ["future"] * 4)
        self.assertEqual((week["daysLogged"], week["daysElapsed"]), (2, 2))
        self.assertEqual(week["totals"]["kcal"], 400)
        self.assertEqual(week["dailyAverage"]["kcal"], 200)
        self.assertEqual(week["dailyAverage"]["waterMl"], 120)
        self.assertEqual(week["daysReported"]["waterMl"], 1)
        self.assertEqual(len(week["days"][2]["entryIds"]), 2)
        month = self.run_tool("food-period", "month")
        self.assertEqual(month["days"][0]["state"], "unlogged")
        self.assertIsNone(month["days"][0]["totals"])
        self.assertEqual(month["daysLogged"], 3)
        self.assertEqual(month["daysElapsed"], 4)

    def test_calendar_periods_include_leap_days_and_cross_years(self):
        for period, anchor, first, last in [
                ("week", "2027-01-01", "2026-12-28", "2027-01-03"),
                ("month", "2024-02-12", "2024-02-01", "2024-02-29"),
                ("quarter", "2026-12-21", "2026-10-01", "2026-12-31"),
                ("year", "2024-02-29", "2024-01-01", "2024-12-31")]:
            self.assertEqual(tuple(map(str, health.calendar_bounds(period, date.fromisoformat(anchor)))), (first, last))

    def test_one_night_written_by_two_sources_is_one_night_and_the_source_with_most_sleep_stands(self):
        def night(source, at, seconds):
            return {"domain": "sleep", "type": "period", "occurredAt": at, "day": "2026-03-04", "source": source, "externalId": f"{source}-1",
                    "payload": {"sleepType": "long_sleep", "totalSleepSeconds": seconds, "deepSleepSeconds": seconds // 5}}
        self.run_tool("add", body=night("oura", "2026-03-03T23:00:00-05:00", 25_200))
        self.run_tool("add", body=night("apple_health", "2026-03-03T23:30:00-05:00", 26_400))
        sleep = self.run_tool("day", "2026-03-04")["sleep"]
        self.assertEqual((sleep["periods"], sleep["totalSleepSeconds"], sleep["deepSleepSeconds"], sleep["mainSleepSeconds"]), (1, 26_400, 5_280, 26_400))

    def test_the_index_rebuilds_to_the_same_day_totals_and_nothing_depends_on_it(self):
        self.run_tool("add", body=meal("2026-03-04T08:00:00-05:00", "Eggs", 300, "c1", note="x"))
        self.run_tool("add", body=meal("2026-03-04T12:00:00-05:00", "Soup", 250.5))
        self.run_tool("add", body={**meal("2026-03-04T13:00:00-05:00", "Coffee", 5), "payload": {"title": "Coffee", "items": [
            {"name": "Coffee", "kcal": 5, "proteinG": 0.3, "carbsG": 0, "fatG": 0, "caffeineMg": 95, "waterMl": 240}]}})
        self.run_tool("add", body={"domain": "sleep", "type": "period", "occurredAt": "2026-03-03T23:00:00-05:00", "day": "2026-03-04", "source": "ring",
                                   "externalId": "s1", "payload": {"sleepType": "long_sleep", "totalSleepSeconds": 25_200, "deepSleepSeconds": 5_000, "efficiency": 90}})
        self.run_tool("add", body={"domain": "sleep", "type": "period", "occurredAt": "2026-03-04T14:00:00-05:00", "source": "ring",
                                   "externalId": "s2", "payload": {"sleepType": "sleep", "totalSleepSeconds": 1_800, "efficiency": 80}})
        self.run_tool("add", body={"domain": "sleep", "type": "score", "occurredAt": "2026-03-04T07:00:00-05:00", "source": "ring", "externalId": "sc1", "payload": {"score": 82}})
        self.run_tool("add", body=weigh("2026-03-03T08:00:00-05:00", 80.0, "w0"))
        self.run_tool("add", body=weigh("2026-03-04T08:00:00-05:00", 79.6, "w1"))
        for at, sys_, dia, external in (("07:00", 130, 85, "b1"), ("07:05", 124, 81, "b2"), ("07:20", 118, 76, "b3"), ("07:29", 120, 80, "b4")):
            self.run_tool("add", body=pressure(f"2026-03-04T{at}:00-05:00", sys_, dia, external, **({"pulseBpm": 60} if external == "b1" else {})))
        before = {"day": self.run_tool("day", "2026-03-04"), "range": self.run_tool("range", "2026-03-03", "2026-03-04")}
        food = before["day"]["food"]["totals"]
        self.assertEqual(food, {"kcal": 555.5, "proteinG": 20.3, "carbsG": 40.0, "fatG": 10.0, "caffeineMg": 95.0, "waterMl": 240.0})
        self.assertEqual(before["day"]["sleep"], {"day": "2026-03-04", "periods": 2, "score": 82, "totalSleepSeconds": 27_000, "deepSleepSeconds": 5_000,
                                                  "remSleepSeconds": None, "lightSleepSeconds": None, "awakeSeconds": None, "timeInBedSeconds": None,
                                                  "mainSleepSeconds": 25_200, "efficiency": 85.0})
        sessions = before["day"]["bloodPressure"]
        self.assertEqual([(s["readings"], s["systolic"], s["diastolic"], s["pulseBpm"]) for s in sessions],
                         [(2, 127.0, 83.0, 60.0), (2, 119.0, 78.0, None)], "07:20 follows 07:05 by 15 minutes, 07:29 follows 07:20 by 9")
        path = health.index_path(self.root)
        self.assertTrue(path.exists())
        built = self.run_tool("rebuild")
        self.assertEqual(oct(path.stat().st_mode & 0o777), "0o600")
        self.assertEqual(built["entries"], 12)

        def sql(statement):
            return self.run_tool("sql", statement)

        indexed = sql("SELECT kcal, protein_g, carbs_g, fat_g, caffeine_mg, water_ml, entries FROM food_day WHERE day = '2026-03-04'")["rows"]
        self.assertEqual(indexed, [{"kcal": 555.5, "protein_g": 20.3, "carbs_g": 40.0, "fat_g": 10.0, "caffeine_mg": 95.0, "water_ml": 240.0, "entries": 3}])
        self.assertEqual(sql("SELECT total_sleep_s, main_sleep_s, score, efficiency FROM sleep_night")["rows"],
                         [{"total_sleep_s": 27_000, "main_sleep_s": 25_200, "score": 82, "efficiency": 85.0}])
        self.assertEqual([r["weight_kg"] for r in sql("SELECT weight_kg FROM weight_series ORDER BY occurred_at")["rows"]], [80.0, 79.6])
        self.assertEqual(sql("SELECT readings, systolic FROM bp_session ORDER BY started_at")["rows"], [{"readings": 2, "systolic": 127.0}, {"readings": 2, "systolic": 119.0}])
        snapshot = lambda: json.dumps({"food": sql("SELECT * FROM food_day ORDER BY day")["rows"], "events": sql("SELECT id, day, payload FROM events ORDER BY id")["rows"]}, sort_keys=True)
        first = snapshot()
        path.unlink()
        self.run_tool("sql", "SELECT 1", code=2)
        self.run_tool("rebuild")
        self.assertEqual(snapshot(), first, "deleting the index lost nothing")
        self.assertEqual({"day": self.run_tool("day", "2026-03-04"), "range": self.run_tool("range", "2026-03-03", "2026-03-04")}, before)
        self.assertEqual(sql("SELECT kcal FROM food_day")["rows"][0]["kcal"], self.run_tool("day", "2026-03-04")["food"]["totals"]["kcal"])
        self.assertNotIn("stale", sql("SELECT 1 AS one"))
        self.run_tool("add", body=weigh("2026-03-04T09:00:00-05:00", 79.0, "w9"))
        self.assertNotIn("stale", sql("SELECT 1 AS one"))
        for statement in ("DELETE FROM events", "ATTACH DATABASE '/tmp/x.db' AS x", "PRAGMA writable_schema = 1", "SELECT 1; SELECT 2"):
            self.run_tool("sql", statement, code=2)
        connection = sqlite3.connect(path)
        self.assertEqual(connection.execute("SELECT count(*) FROM events").fetchone()[0], 13, "refused statements changed nothing")
        connection.close()

    def test_a_query_reads_the_files_and_filters(self):
        self.run_tool("add", body=weigh("2026-03-02T08:00:00-05:00", 80, "a"))
        self.run_tool("add", body=weigh("2026-03-03T08:00:00-05:00", 79.8, "b"))
        self.run_tool("add", body=meal("2026-03-03T12:00:00-05:00", "Lunch", 600))
        self.assertEqual(self.run_tool("query", "--domain", "weight")["count"], 2)
        self.assertEqual([e["externalId"] for e in self.run_tool("query", "--domain", "weight", "--from", "2026-03-03")["entries"]], ["b"])
        self.assertEqual(self.run_tool("query", "--source", "meals")["count"], 1)
        self.assertEqual(len(self.run_tool("query", "--limit", "1")["entries"]), 1)

    def test_a_day_counts_the_metric_rows_but_does_not_list_a_hundred_of_them(self):
        self.run_tool("add", body=weigh("2026-03-03T08:00:00-05:00", 80, "a"))
        for name in ("HeartRate", "StepCount"):
            self.run_tool("add", body={"domain": "metric", "type": "daily", "occurredAt": "2026-03-03T00:00:00-05:00", "source": "apple_health",
                                       "externalId": f"daily:{name}:2026-03-03", "payload": {"metric": name, "unit": "count", "sum": 1}})
        day = self.run_tool("day", "2026-03-03")
        self.assertEqual(day["domains"], {"weight": 1, "metric": 2})
        self.assertEqual([e["domain"] for e in day["entries"]], ["weight"])
        self.assertEqual(self.run_tool("query", "--domain", "metric", "--from", "2026-03-03", "--to", "2026-03-03")["count"], 2)

    def test_a_line_cut_short_by_a_crash_is_counted_and_costs_nothing_else(self):
        self.run_tool("add", body=weigh("2026-03-04T08:00:00-05:00", 80, "a"))
        log = self.root / "evidence/health/events/2026-03.jsonl"
        with log.open("a") as handle:
            handle.write('{"schemaVersion":1,"event":"logged","id":"weight-torn","recordedAt":"2026-03-04T12:3')
        day = self.run_tool("day")
        self.assertEqual((day["count"], day["unreadableLines"]), (1, 1))
        added = self.run_tool("add", body=weigh("2026-03-04T09:00:00-05:00", 79, "b"))
        self.assertEqual(added["unreadableLines"], 1)
        self.assertEqual(json.loads(log.read_text().splitlines()[-1])["externalId"], "b", "the next entry is not joined onto the torn line")

    def test_an_importer_creates_revises_or_leaves_each_entry_and_never_brings_back_a_removal(self):
        day = {"domain": "activity", "type": "daily", "occurredAt": "2026-03-04T00:00:00-05:00", "source": "ring", "externalId": "a1", "payload": {"steps": 3_000}}
        zone = ZoneInfo(ZONE)

        def sync(*events, at=NOW):
            with health.Log(self.root, zone, at) as log:
                return [(log.upsert(event)[1]) for event in events]

        self.assertEqual(sync(day, day), ["created", "unchanged"])
        self.assertEqual(sync({**day, "payload": {"steps": 9_000}}), ["revised"], "the provider updates a day as it goes")
        self.assertEqual(sync({**day, "payload": {"steps": 9_000}}, {**day, "payload": {"steps": 9_000}}), ["unchanged", "unchanged"])
        self.assertEqual(len(self.lines()), 2)
        entry = self.run_tool("query", "--domain", "activity")["entries"][0]
        self.run_tool("revise", entry["id"], body={"privacy": "private", "note": "mine"})
        self.assertEqual(sync({**day, "payload": {"steps": 9_500}}), ["revised"])
        kept = self.run_tool("query", "--domain", "activity", "--include-private")["entries"][0]
        self.assertEqual((kept["privacy"], kept["note"], kept["payload"]["steps"]), ("private", "mine", 9_500))
        self.run_tool("remove", entry["id"])
        self.assertEqual(sync(day), ["removed"])
        self.assertEqual(self.run_tool("query", "--domain", "activity", "--include-private")["count"], 0)

    def test_a_rerun_import_creates_no_duplicates(self):
        zone = ZoneInfo(ZONE)
        batch = [weigh("2026-03-04T08:00:00-05:00", 80, "w1"), pressure("2026-03-04T08:05:00-05:00", 120, 80, "b1"), meal("2026-03-04T09:00:00-05:00", "Toast", 100, "c1")]
        for _ in range(3):
            with health.Log(self.root, zone, NOW) as log:
                for event in batch:
                    log.upsert(event)
        self.assertEqual(len(self.lines()), 3)
        self.assertEqual(self.run_tool("query")["count"], 3)

    def test_the_old_meal_log_moves_over_once_with_its_ids_history_and_day_totals(self):
        old = self.root / "evidence/meals/events"
        old.mkdir(parents=True)

        def logged(entry_id, event, recorded, eaten, title, kcal, capture, items=None):
            items = items or [{"name": title, "amount": None, "kcal": kcal, "proteinG": 10.0, "carbsG": 20.0, "fatG": 5.0}]
            totals = {"kcal": sum(i["kcal"] for i in items), "proteinG": 10.0 * len(items), "carbsG": 20.0 * len(items), "fatG": 5.0 * len(items)}
            return {"schemaVersion": 1, "event": event, "id": entry_id, "recordedAt": recorded, "eatenAt": eaten, "day": eaten[:10], "kind": "meal",
                    "title": title, "items": items, "totals": totals, "confidence": "medium", "assumptions": "a guess", "note": "n",
                    "source": {"captureId": capture, "thread": "https://slack.example/t"}, "estimator": {"model": "m"}}

        february = [logged("meal-aaaaaaaaaa", "logged", "2026-02-27T13:00:00-05:00", "2026-02-27T12:00:00-05:00", "Old lunch", 400, "c0")]
        march = [
            logged("meal-bbbbbbbbbb", "logged", "2026-03-04T08:30:00-05:00", "2026-03-04T08:00:00-05:00", "Eggs", 300, "c1"),
            logged("meal-cccccccccc", "logged", "2026-03-04T12:30:00-05:00", "2026-03-04T12:00:00-05:00", "Soup", 200, None),
            logged("meal-bbbbbbbbbb", "revised", "2026-03-04T09:00:00-05:00", "2026-03-04T08:00:00-05:00", "Eggs and toast", 450, "c1",
                   items=[{"name": "Eggs", "amount": "2", "kcal": 300.0, "proteinG": 12.0, "carbsG": 1.0, "fatG": 13.0}, {"name": "Toast", "amount": "1", "kcal": 150.0, "proteinG": 4.0, "carbsG": 23.0, "fatG": 1.0}]),
            logged("meal-dddddddddd", "logged", "2026-03-04T15:00:00-05:00", "2026-03-04T14:00:00-05:00", "Mistake", 999, "c9"),
            {"schemaVersion": 1, "event": "removed", "id": "meal-dddddddddd", "recordedAt": "2026-03-04T15:05:00-05:00", "day": "2026-03-04"},
        ]
        (old / "2026-02.jsonl").write_text("".join(json.dumps(e) + "\n" for e in february))
        (old / "2026-03.jsonl").write_text("".join(json.dumps(e) + "\n" for e in march) + '{"schemaVersion":1,"event":"logged","id":"meal-torn')
        evidence = {p.name: p.read_bytes() for p in old.glob("*.jsonl")}

        def day(value):
            out = io.StringIO()
            self.assertEqual(meals.main(["--tz", ZONE, "day", value], stdout=out, now=NOW), 0)
            return json.loads(out.getvalue())

        self.assertEqual(day("2026-03-04")["count"], 0, "nothing reads the old directory")
        result = self.run_tool("migrate-meals")
        self.assertEqual((result["migrated"], result["alreadyThere"], result["conflicts"], result["unreadableLines"]), (6, 0, [], 1))
        self.assertEqual({p.name: p.read_bytes() for p in old.glob("*.jsonl")}, evidence, "the old files are untouched evidence")
        march_day = day("2026-03-04")
        self.assertEqual([(e["id"], e["title"]) for e in march_day["entries"]], [("meal-bbbbbbbbbb", "Eggs and toast"), ("meal-cccccccccc", "Soup")])
        self.assertEqual(march_day["totals"], {"kcal": 650.0, "proteinG": 26.0, "carbsG": 44.0, "fatG": 19.0})
        self.assertEqual(march_day["entries"][0]["source"], {"captureId": "c1", "thread": "https://slack.example/t"})
        self.assertEqual(march_day["entries"][0]["estimator"], {"model": "m"})
        self.assertEqual(day("2026-02-27")["totals"]["kcal"], 400.0)
        self.assertEqual(self.lines("2026-03.jsonl").__len__(), 5)
        self.assertEqual([json.loads(line)["event"] for line in self.lines("2026-03.jsonl")], ["logged", "logged", "revised", "logged", "removed"], "the history came with it")
        filed = {p.name: p.read_bytes() for p in (self.root / "evidence/health/events").glob("*.jsonl")}
        again = self.run_tool("migrate-meals")
        self.assertEqual((again["migrated"], again["alreadyThere"]), (0, 6), "a second run adds nothing")
        self.assertEqual({p.name: p.read_bytes() for p in (self.root / "evidence/health/events").glob("*.jsonl")}, filed)
        self.assertEqual(day("2026-03-04"), march_day)
        # The capture rule still holds across the move: c1 is taken, and the removed c9 is free again.
        body = {"eatenAt": "2026-03-04T10:00:00-05:00", "title": "Again", "confidence": "low", "captureId": "c1", "items": [{"name": "x", "kcal": 1, "proteinG": 0, "carbsG": 0, "fatG": 0}]}
        self.assertEqual(meals.main(["--tz", ZONE, "add"], stdin=io.StringIO(json.dumps(body)), stdout=io.StringIO(), now=NOW), 2)
        self.assertEqual(meals.main(["--tz", ZONE, "add"], stdin=io.StringIO(json.dumps({**body, "captureId": "c9"})), stdout=io.StringIO(), now=NOW), 0)

    def test_a_meal_logged_before_the_move_does_not_lose_its_capture_to_the_old_log(self):
        old = self.root / "evidence/meals/events"
        old.mkdir(parents=True)
        entry = {"schemaVersion": 1, "event": "logged", "id": "meal-eeeeeeeeee", "recordedAt": "2026-03-04T08:30:00-05:00", "eatenAt": "2026-03-04T08:00:00-05:00",
                 "day": "2026-03-04", "kind": "meal", "title": "Old", "items": [{"name": "Old", "amount": None, "kcal": 1.0, "proteinG": 0.0, "carbsG": 0.0, "fatG": 0.0}],
                 "totals": {}, "confidence": "low", "assumptions": None, "note": None, "source": {"captureId": "cx", "thread": None}, "estimator": {"model": None}}
        (old / "2026-03.jsonl").write_text(json.dumps(entry) + "\n")
        body = {"eatenAt": "2026-03-04T10:00:00-05:00", "title": "New", "confidence": "low", "captureId": "cx", "items": [{"name": "x", "kcal": 1, "proteinG": 0, "carbsG": 0, "fatG": 0}]}
        self.assertEqual(meals.main(["--tz", ZONE, "add"], stdin=io.StringIO(json.dumps(body)), stdout=io.StringIO(), now=NOW), 0)
        result = self.run_tool("migrate-meals")
        self.assertEqual((result["migrated"], len(result["conflicts"])), (0, 1))
        self.assertEqual(result["conflicts"][0]["id"], "meal-eeeeeeeeee")

    def test_the_time_zone_and_data_root_must_be_named(self):
        self.assertEqual(health.main(["--tz", "Mars/Olympus", "day"], stdout=io.StringIO()), 2)
        os.environ.pop("HUMANWARE_DATA_ROOT")
        self.assertEqual(health.main(["--tz", ZONE, "day"], stdout=io.StringIO()), 2)


if __name__ == "__main__":
    unittest.main()
