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
        self.assertEqual(today["burn"], {"totalCalories": 2650, "activeCalories": 610, "steps": 9000})
        self.assertEqual(today["weightKg"], 80.5)
        self.assertEqual([(w["type"], w["durationSeconds"], w["source"]) for w in today["workouts"]], [("rowing", 1800, "oura")])
        week = document["weeks"][-1]
        self.assertEqual((week["workouts"], week["sleepAverageSeconds"], week["burnAverageCalories"]), ({"count": 1, "durationSeconds": 1800}, 27000, 2650))

    def test_a_source_is_live_with_data_waiting_once_an_importer_has_run_and_otherwise_not_connected(self):
        self.log("food", "meal", "2026-03-04T08:00:00-08:00", {"title": "Eggs", "items": [EGGS]})
        states = lambda: {source["id"]: source["state"] for source in self.build()["sources"]}  # noqa: E731
        self.assertEqual(states(), {"food": "live", "sleep": "not_connected", "burn": "not_connected", "workout": "not_connected", "weight": "not_connected"})
        state = self.root / "operations" / "state" / "health"
        state.mkdir(parents=True)
        (state / "oura.json").write_text("{}")
        self.assertEqual(states(), {"food": "live", "sleep": "waiting", "burn": "waiting", "workout": "not_connected", "weight": "not_connected"})
        (state / "apple_health.json").write_text("{}")
        self.assertEqual(states(), {"food": "live", "sleep": "waiting", "burn": "waiting", "workout": "waiting", "weight": "waiting"})

    def test_apple_health_alone_connects_sleep_calories_workouts_and_weight(self):
        state = self.root / "operations" / "state" / "health"
        state.mkdir(parents=True)
        (state / "apple_health.json").write_text("{}")
        rows = {source["id"]: (source["state"], source["importer"]) for source in self.build()["sources"]}
        self.assertEqual(rows, {"food": ("empty", None), "sleep": ("waiting", "apple_health"), "burn": ("waiting", "apple_health"),
                                "workout": ("waiting", "apple_health"), "weight": ("waiting", "apple_health")})

    def test_a_source_is_live_whoever_wrote_its_data_and_names_the_importer_that_did(self):
        self.log("activity", "daily", "2026-03-04T00:00:00-08:00", {"totalCalories": 2322.6, "activeCalories": 612.3, "steps": 9120, "via": "Apple Health"}, "apple_health")
        self.log("weight", "weigh_in", "2026-03-04T07:00:00-08:00", {"weightKg": 80.5}, "withings")
        self.log("workout", "session", "2026-03-04T17:00:00-08:00", {"activity": "running", "durationSeconds": 1800}, "apple_health")
        self.log("sleep", "period", "2026-03-04T06:30:00-08:00", {"sleepType": "long_sleep", "totalSleepSeconds": 27000}, "hand")
        rows = {source["id"]: (source["state"], source["importer"]) for source in self.build()["sources"]}
        self.assertEqual(rows, {"food": ("empty", None), "sleep": ("live", "oura"), "burn": ("live", "apple_health"),
                                "workout": ("live", "apple_health"), "weight": ("live", "withings")})
        burn = next(day for day in self.build()["days"] if day["day"] == "2026-03-04")["burn"]
        self.assertEqual(burn, {"totalCalories": 2322.6, "activeCalories": 612.3, "steps": 9120}, "calories burned has data")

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
        self.assertEqual([p.name for p in path.parent.iterdir()], ["current.json"])


if __name__ == "__main__":
    unittest.main()
