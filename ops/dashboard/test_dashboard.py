"""Tests for the dashboard's data file. Made-up events only; nothing here is anyone's diet."""
from datetime import datetime
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from zoneinfo import ZoneInfo

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import dashboard  # noqa: E402

health = dashboard.health
ZONE = ZoneInfo("America/Los_Angeles")
WEDNESDAY = datetime(2026, 3, 4, 18, 30, tzinfo=ZONE)  # ISO week 10, Monday is March 2
EGGS = {"name": "Eggs", "amount": "2", "kcal": 180, "proteinG": 12.5, "carbsG": 1, "fatG": 13}
SHAKE = {"name": "Shake", "amount": "1", "kcal": 200, "proteinG": 40, "carbsG": 4, "fatG": 2}


class Dashboard(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.root = Path(self.dir.name)
        os.environ["HUMANWARE_DATA_ROOT"] = self.dir.name
        self.addCleanup(os.environ.pop, "HUMANWARE_DATA_ROOT", None)

    def log(self, domain, kind, at, payload, source="agent", day=None):
        event = {"domain": domain, "type": kind, "occurredAt": at, "source": source, "payload": payload}
        if day:
            event["day"] = day
        with health.Log(self.root, ZONE, WEDNESDAY) as log:
            return log.add(event)

    def targets(self, body):
        path = self.root / "targets.json"
        path.write_text(json.dumps(body))
        return path

    def build(self, **kwargs):
        return dashboard.build(self.root, ZONE, WEDNESDAY, **kwargs)

    def test_today_sums_come_from_the_health_log_and_the_running_total_steps_at_each_meal(self):
        self.log("food", "meal", "2026-03-04T08:00:00-08:00", {"title": "Eggs", "items": [EGGS]})
        self.log("food", "drink", "2026-03-04T12:15:00-08:00", {"title": "Shake", "items": [SHAKE]})
        document = self.build()
        today = next(day for day in document["days"] if day["day"] == "2026-03-04")
        self.assertEqual(today["food"], {"count": 2, "totals": {"kcal": 380, "proteinG": 52.5, "carbsG": 5, "fatG": 15},
                                         "energy": {"proteinG": 210, "carbsG": 20, "fatG": 135}})
        self.assertEqual([(m["at"], m["title"], m["totals"]["proteinG"]) for m in document["meals"]],
                         [("2026-03-04T08:00-08:00", "Eggs", 12.5), ("2026-03-04T12:15-08:00", "Shake", 40)])
        self.assertEqual([m["energy"] for m in document["meals"]],
                         [{"proteinG": 50, "carbsG": 4, "fatG": 117}, {"proteinG": 160, "carbsG": 16, "fatG": 18}])
        self.assertEqual([(p["at"][11:16], p["proteinG"], p["kcal"]) for p in document["timeline"]], [("08:00", 12.5, 180), ("12:15", 52.5, 380)])

    def test_energy_by_macro_uses_four_four_nine_and_counts_alcohol_only_when_there_is_some(self):
        wine = {"name": "Wine", "amount": "1 glass", "kcal": 125, "proteinG": 0.1, "carbsG": 4, "fatG": 0, "alcoholG": 15}
        self.log("food", "drink", "2026-03-04T17:00:00-08:00", {"title": "Wine", "items": [wine]})
        self.log("food", "meal", "2026-03-03T08:00:00-08:00", {"title": "Eggs", "items": [EGGS]})
        by_day = {day["day"]: day["food"]["energy"] for day in self.build()["days"]}
        self.assertEqual(by_day["2026-03-04"], {"proteinG": 0.4, "carbsG": 16, "fatG": 0, "alcoholG": 105})
        self.assertEqual(by_day["2026-03-03"], {"proteinG": 50, "carbsG": 4, "fatG": 117})
        self.assertEqual(by_day["2026-03-02"], {"proteinG": 0, "carbsG": 0, "fatG": 0})

    def test_the_window_is_five_whole_weeks_ending_this_sunday_and_later_days_are_future(self):
        document = self.build()
        self.assertEqual((len(document["days"]), document["days"][0]["day"], document["days"][-1]["day"]), (35, "2026-02-02", "2026-03-08"))
        self.assertEqual([day["day"] for day in document["days"] if day["future"]], ["2026-03-05", "2026-03-06", "2026-03-07", "2026-03-08"])
        self.assertEqual([week["id"] for week in document["weeks"]], ["2026-W06", "2026-W07", "2026-W08", "2026-W09", "2026-W10"])
        self.assertEqual([week["current"] for week in document["weeks"]], [False, False, False, False, True])

    def test_a_week_counts_only_logged_days_and_an_unlogged_day_is_not_a_zero(self):
        self.log("food", "meal", "2026-03-02T09:00:00-08:00", {"title": "Eggs", "items": [EGGS]})
        self.log("food", "meal", "2026-03-04T09:00:00-08:00", {"title": "Shake", "items": [SHAKE]})
        week = self.build()["weeks"][-1]
        self.assertEqual((week["daysElapsed"], week["daysLogged"]), (3, 2))
        self.assertEqual(week["totals"], {"kcal": 380, "proteinG": 52.5, "carbsG": 5, "fatG": 15})

    def test_a_target_applies_from_its_day_and_the_week_target_adds_only_the_days_that_have_one(self):
        path = self.targets({"trackingStart": "2026-03-03", "targets": [{"from": "2026-03-03", "proteinG": 100}, {"from": "2026-03-06", "proteinG": 120}]})
        document = self.build(targets_path=path)
        by_day = {day["day"]: day for day in document["days"]}
        self.assertEqual([by_day[d]["targets"] for d in ("2026-03-02", "2026-03-03", "2026-03-06")], [{}, {"proteinG": 100}, {"proteinG": 120}])
        self.assertEqual([by_day[d]["official"] for d in ("2026-03-02", "2026-03-03")], [False, True])
        self.assertEqual([by_day[d]["targetEnergy"] for d in ("2026-03-02", "2026-03-06")], [{}, {"proteinG": 480}])
        self.assertEqual(document["targets"], {"proteinG": 100})
        self.assertEqual(document["weeks"][-1]["targets"], {"proteinG": 100 * 3 + 120 * 3})

    def test_without_a_targets_file_there_are_no_targets_and_no_day_is_official(self):
        document = self.build(targets_path=self.root / "absent.json")
        self.assertEqual((document["targets"], document["trackingStart"]), ({}, None))
        self.assertFalse(any(day["official"] or day["targets"] for day in document["days"]))

    def test_a_malformed_targets_file_is_refused_and_nothing_is_written(self):
        for body in ({"targets": [{"from": "March", "proteinG": 100}]}, {"targets": [{"from": "2026-03-01", "protein": 100}]},
                     {"targets": [{"from": "2026-03-01", "proteinG": -5}]}, {"trackingStart": "soon"}):
            path = self.targets(body)
            out = io.StringIO()
            self.assertEqual(dashboard.main(["--tz", str(ZONE), "--targets", str(path), "build"], stdout=out, now=WEDNESDAY), 2, body)
        self.assertFalse((self.root / "generated" / "dashboard").exists())

    def test_sleep_burn_weight_and_workouts_are_read_from_their_events(self):
        self.log("sleep", "period", "2026-03-04T06:30:00-08:00", {"sleepType": "long_sleep", "totalSleepSeconds": 27000, "bedtimeStart": "x", "bedtimeEnd": "y"}, "oura", "2026-03-04")
        self.log("sleep", "score", "2026-03-04T06:31:00-08:00", {"score": 82}, "oura", "2026-03-04")
        self.log("activity", "daily", "2026-03-04T04:00:00-08:00", {"totalCalories": 2650, "activeCalories": 610, "steps": 9000}, "oura")
        self.log("weight", "weigh_in", "2026-03-04T07:00:00-08:00", {"weightKg": 80.5}, "withings")
        self.log("workout", "session", "2026-03-04T17:00:00-08:00", {"activity": "rowing", "durationSeconds": 1800, "calories": 300}, "oura")
        document = self.build()
        today = next(day for day in document["days"] if day["day"] == "2026-03-04")
        self.assertEqual(today["sleep"], {"totalSleepSeconds": 27000, "score": 82})
        self.assertEqual(today["burn"], {"totalCalories": 2650, "activeCalories": 610, "steps": 9000, "estimated": False})
        self.assertEqual(today["weightKg"], 80.5)
        self.assertEqual([(w["type"], w["durationSeconds"], w["source"]) for w in today["workouts"]], [("rowing", 1800, "oura")])
        week = document["weeks"][-1]
        self.assertEqual((week["workouts"], week["sleepAverageSeconds"], week["burnAverageCalories"]), ({"count": 1, "durationSeconds": 1800}, 27000, 2650))

    def integrations(self):
        return {row["id"]: row for row in self.build()["integrations"]}

    def test_settings_lists_integrations_not_kinds_of_data(self):
        rows = self.build()["integrations"]
        self.assertEqual([(r["id"], r["name"], r["state"]) for r in rows], [
            ("apple_health", "Apple Health", "not_connected"), ("oura", "Oura", "no_data"), ("apple_watch", "Apple Watch", "no_data"),
            ("withings", "Withings", "no_data"), ("omron", "OMRON", "no_data")])
        self.assertEqual({r["id"]: r["supplies"] for r in rows if r["state"] == "no_data"},
                         {"oura": ["sleep"], "apple_watch": ["workouts"], "withings": ["weight"], "omron": ["blood pressure"]})

    def test_apple_health_is_connected_once_its_importer_has_run_and_says_when(self):
        state = self.root / "operations" / "state" / "health"
        state.mkdir(parents=True)
        (state / "apple_health.json").write_text('{"lastImportAt": "2026-03-04T11:20:00-08:00"}')
        row = self.integrations()["apple_health"]
        self.assertEqual((row["state"], row["lastAt"], row["supplies"]), ("connected", "2026-03-04T11:20:00-08:00", []))
        (state / "apple_health.json").write_text("not json")
        self.assertEqual((self.integrations()["apple_health"]["state"], self.integrations()["apple_health"]["lastAt"]), ("connected", None))

    def test_each_writer_through_apple_health_is_its_own_integration_with_what_it_supplies(self):
        self.log("activity", "daily", "2026-03-04T00:00:00-08:00", {"activeCalories": 612.3, "steps": 9120, "via": "Apple Health"}, "apple_health")
        self.log("sleep", "period", "2026-03-03T22:30:00-08:00", {"sleepType": "long_sleep", "totalSleepSeconds": 27000, "via": "Oura"}, "apple_health", "2026-03-04")
        self.log("workout", "session", "2026-03-04T17:00:00-08:00", {"activity": "running", "durationSeconds": 1800, "via": "Sam\u2019s Apple Watch"}, "apple_health")
        self.log("workout", "session", "2026-03-03T17:00:00-08:00", {"activity": "cycling", "durationSeconds": 900, "via": "Zwift"}, "apple_health")
        self.log("blood_pressure", "reading", "2026-03-04T07:00:00-08:00", {"systolic": 118, "diastolic": 76, "via": "OMRON connect"}, "apple_health")
        self.log("weight", "weigh_in", "2026-03-04T07:05:00-08:00", {"weightKg": 80.5}, "withings")
        self.log("sleep", "period", "2026-03-02T06:30:00-08:00", {"sleepType": "long_sleep", "totalSleepSeconds": 100}, "owner", "2026-03-02")
        rows = self.integrations()
        self.assertEqual({k: (r["name"], r["state"], r["supplies"], r["through"]) for k, r in rows.items()}, {
            "apple_health": ("Apple Health", "not_connected", ["calories burned and steps"], None),
            "oura": ("Oura", "live", ["sleep"], "Apple Health"),
            "apple_watch": ("Apple Watch", "live", ["workouts"], "Apple Health"),
            "withings": ("Withings", "live", ["weight"], None),
            "omron": ("OMRON", "live", ["blood pressure"], "Apple Health"),
            "zwift": ("Zwift", "live", ["workouts"], "Apple Health")})
        self.assertEqual(rows["apple_watch"]["lastAt"], "2026-03-04T17:00:00-08:00")

    def test_a_writer_outside_the_known_list_is_listed_only_while_it_still_writes(self):
        self.log("workout", "session", "2026-01-20T17:00:00-08:00", {"activity": "running", "durationSeconds": 900, "via": "Runkeeper"}, "apple_health")
        self.log("workout", "session", "2026-02-20T17:00:00-08:00", {"activity": "cycling", "durationSeconds": 900, "via": "Zwift"}, "apple_health")
        self.log("blood_pressure", "reading", "2026-01-10T07:00:00-08:00", {"systolic": 118, "diastolic": 76, "via": "OMRON connect"}, "apple_health")
        rows = self.integrations()
        self.assertNotIn("runkeeper", rows, "last wrote 43 days ago")
        self.assertEqual(rows["zwift"]["state"], "live", "wrote 12 days ago")
        self.assertEqual((rows["omron"]["state"], rows["omron"]["lastAt"]), ("live", "2026-01-10T07:00:00-08:00"), "a known integration stays, with its date")
        self.assertNotIn("sources", self.build())

    def test_every_other_apple_health_measurement_is_a_supply_and_a_private_one_is_not_in_the_file_at_all(self):
        self.log("metric", "daily", "2026-03-04T00:00:00-08:00", {"metric": "HeartRate", "unit": "count/min", "avg": 70, "via": "Apple Health"}, "apple_health")
        with health.Log(self.root, ZONE, WEDNESDAY) as log:
            log.add({"domain": "metric", "type": "category", "occurredAt": "2026-03-04T00:00:00-08:00", "source": "apple_health", "privacy": "private",
                     "externalId": "category:MenstrualFlow:2026-03-04:2", "payload": {"metric": "MenstrualFlow", "value": 2, "via": "Apple Health"}})
        built = self.build()
        self.assertEqual(self.integrations()["apple_health"]["supplies"], ["other measurements"])
        self.assertNotIn("MenstrualFlow", json.dumps(built))

    def test_a_day_the_watch_came_off_and_today_take_the_typical_resting_energy_and_say_so(self):
        for day, resting in (("2026-02-27", 2200), ("2026-02-28", 2300), ("2026-03-01", 2250), ("2026-03-02", 2240), ("2026-03-03", 900)):
            self.log("activity", "daily", f"{day}T00:00:00-08:00", {"activeCalories": 500, "restingCalories": resting, "totalCalories": 500 + resting, "via": "Apple Health"}, "apple_health")
        self.log("activity", "daily", "2026-03-04T00:00:00-08:00", {"activeCalories": 64.6, "steps": 627, "via": "Apple Health"}, "apple_health")
        burn = {day["day"]: day["burn"] for day in self.build()["days"] if day["burn"]}
        self.assertEqual((burn["2026-03-02"]["totalCalories"], burn["2026-03-02"]["estimated"]), (2740, False), "a whole day stands as measured")
        self.assertEqual((burn["2026-03-03"]["totalCalories"], burn["2026-03-03"]["estimated"]), (2740.0, True), "500 active plus the median resting day, 2240")
        self.assertEqual((burn["2026-03-04"]["totalCalories"], burn["2026-03-04"]["estimated"]), (2304.6, True), "today: active so far plus a whole resting day")

    def test_without_a_typical_day_only_a_whole_measured_total_is_shown(self):
        self.log("activity", "daily", "2026-03-03T00:00:00-08:00", {"activeCalories": 500, "restingCalories": 900, "totalCalories": 1400, "via": "Apple Health"}, "apple_health")
        self.log("activity", "daily", "2026-03-04T00:00:00-08:00", {"activeCalories": 64.6, "via": "Apple Health"}, "apple_health")
        burn = {day["day"]: day["burn"] for day in self.build()["days"] if day["burn"]}
        self.assertEqual(burn["2026-03-03"], {"totalCalories": 1400, "activeCalories": 500, "steps": None, "estimated": False})
        self.assertEqual(burn["2026-03-04"], {"totalCalories": None, "activeCalories": 64.6, "steps": None, "estimated": False})

    def test_explore_includes_earlier_food_without_capture_details_or_superseded_rows(self):
        event = self.log("food", "meal", "2026-03-01T10:00:00-08:00",
                         {"title": "Previous", "items": [EGGS]})
        with health.Log(self.root, ZONE, WEDNESDAY) as log:
            log.revise(event["id"], {"note": "omit", "payload": {"title": "Updated", "thread": "omit",
                                                                 "items": [{**SHAKE, "opaque": "omit"}]}})
        doc = self.build()
        self.assertEqual(doc["meals"], [])
        row, = doc["mealHistory"]
        self.assertEqual((row["id"], row["day"], row["title"]), (event["id"], "2026-03-01", "Updated"))
        self.assertNotIn("omit", json.dumps(row))
        self.assertEqual(row["totals"], next(d for d in doc["days"] if d["day"] == row["day"])["food"]["totals"])
        with health.Log(self.root, ZONE, WEDNESDAY) as log:
            log.remove(event["id"])
        self.assertEqual(self.build()["mealHistory"], [])

    def test_private_entries_never_reach_the_file(self):
        with health.Log(self.root, ZONE, WEDNESDAY) as log:
            log.add({"domain": "food", "type": "meal", "occurredAt": "2026-03-04T08:00:00-08:00", "source": "agent",
                     "payload": {"title": "Secret supper", "items": [EGGS]}, "privacy": "private"})
        document = self.build()
        self.assertEqual(document["meals"], [])
        self.assertNotIn("Secret supper", json.dumps(document))

    def test_the_weeks_review_gives_priorities_and_carried_groups_and_placeholders_are_dropped(self):
        reviews = self.root / "weekly"
        (reviews / "2026-W10").mkdir(parents=True)
        (reviews / "2026-W10" / "review.md").write_text(
            "# Week 10\n\n## Priorities\n\n- Ship the thing\n- (set at kickoff: three at most)\n\n## Open items carried forward\n\n"
            "Unchanged since last week. Delete what is done.\n\nHouse\n- Fix the gate\n- Call the roofer\n\nWork\n- Write the memo\n\n## Done\n\n- Not this\n")
        review = self.build(reviews_root=reviews)["review"]
        self.assertEqual(review, {"week": "2026-W10", "priorities": ["Ship the thing"],
                                  "carried": [{"group": "House", "items": ["Fix the gate", "Call the roofer"]}, {"group": "Work", "items": ["Write the memo"]}]})
        self.assertIsNone(self.build(reviews_root=self.root / "nowhere")["review"])

    def test_build_writes_the_file_whole_and_private_and_names_what_it_wrote(self):
        self.log("food", "meal", "2026-03-04T08:00:00-08:00", {"title": "Eggs", "items": [EGGS]})
        out = io.StringIO()
        self.assertEqual(dashboard.main(["--tz", str(ZONE), "build"], stdout=out, now=WEDNESDAY), 0)
        path = self.root / "generated" / "dashboard" / "current.json"
        self.assertEqual(json.loads(out.getvalue()), {"written": str(path), "today": "2026-03-04", "meals": 1, "unreadableLines": 0})
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        self.assertEqual(json.loads(path.read_text())["schemaVersion"], 1)
        self.assertNotIn("history", json.loads(path.read_text()))
        history = path.parent / "history.json"
        self.assertEqual(history.stat().st_mode & 0o777, 0o600)
        self.assertIsNone(json.loads(history.read_text())["appleHealthAt"])
        state = self.root / "operations/state/health/apple_health.json"
        state.parent.mkdir(parents=True, exist_ok=True)
        state.write_text(json.dumps({"lastImportAt": "2026-03-01T12:00:00-08:00"}))
        dashboard.write(self.root, self.build())
        self.assertEqual(json.loads(history.read_text())["appleHealthAt"], "2026-03-01T12:00:00-08:00")

    def test_history_includes_old_sessions_but_not_private_data_or_notes(self):
        stamp = "2024-03-04T08:00:00-08:00"
        self.log("workout", "swimming", stamp, {"distanceMeters": 200, "heartRates": [[20.125, 111.5]], "track": [[30, 100, 120], [60, 200]], "note": "secret"})
        self.log("weight", "scale", stamp, {"weightKg": 80})
        with health.Log(self.root, ZONE, WEDNESDAY) as log:
            log.add({"domain": "workout", "type": "secret", "occurredAt": stamp, "source": "agent",
                     "payload": {"durationSeconds": 150, "heartRates": [[15, 99]]}, "privacy": "private"})
        history = self.build()["history"]
        self.assertEqual([w["heartRates"] for w in history["workouts"]], [[[20.125, 111.5]]])
        self.assertEqual(history["workouts"][0]["track"][0], [30, 100, 120])
        self.assertEqual(history["readings"][0]["values"], {"weightKg": 80})
        self.assertNotIn("secret", json.dumps(history))


if __name__ == "__main__":
    unittest.main()
