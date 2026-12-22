"""Tests for the Apple Health importer. Documents are made up in the shape the iPhone app sends; nothing is anyone's body."""
from datetime import datetime
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
from zoneinfo import ZoneInfo

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import apple_health  # noqa: E402
import health  # noqa: E402

ZONE = ZoneInfo("America/New_York")
NOW = datetime(2026, 3, 5, 9, 0, tzinfo=ZONE)


def seg(start, end, stage, via="Oura"):
    return {"start": f"2026-03-{start}:00-05:00", "end": f"2026-03-{end}:00-05:00", "stage": stage, "via": via}


def document(**parts):
    return {"schema": apple_health.SCHEMA, "generatedAt": "2026-03-05T14:00:00Z", "timeZone": "America/New_York",
            "fromDay": "2026-02-20", "toDay": "2026-03-05", **parts}


# The night of 2026-03-03 to 03-04 by Oura: 23:00 to 07:00, 30 minutes awake, then a nap that afternoon.
OURA_NIGHT = [seg("03T23:00", "04T00:30", "core"), seg("04T00:30", "04T01:30", "deep"), seg("04T01:30", "04T02:00", "awake"),
              seg("04T02:00", "04T04:00", "rem"), seg("04T04:00", "04T07:00", "core")]
NAP = [seg("04T14:00", "04T14:40", "asleep")]


class Importer(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        self.addCleanup(self.directory.cleanup)

    def run_import(self, doc, now=NOW):
        path = self.root / "incoming.health"
        path.write_text(json.dumps(doc))
        return apple_health.run(path, self.root, ZONE, now)

    def entries(self, **filters):
        rows, _ = health.standing(self.root)
        return [e for e in rows if all(e[k] == v for k, v in filters.items())]

    def test_a_day_adds_active_and_resting_energy_only_when_both_are_known(self):
        self.run_import(document(days=[
            {"day": "2026-03-04", "activeKcal": 612.34, "restingKcal": 1710.26, "steps": 9120.0},
            {"day": "2026-03-03", "activeKcal": 300, "steps": 4000},
            {"day": "2026-03-02", "restingKcal": 1650, "steps": 100}]))
        by_day = {e["day"]: e for e in self.entries(domain="activity")}
        self.assertEqual(by_day["2026-03-04"]["payload"],
                         {"via": "Apple Health", "activeCalories": 612.3, "restingCalories": 1710.3, "totalCalories": 2322.6, "steps": 9120})
        self.assertEqual(by_day["2026-03-04"]["externalId"], "activity:2026-03-04")
        self.assertEqual(by_day["2026-03-04"]["type"], "daily")
        self.assertNotIn("totalCalories", by_day["2026-03-03"]["payload"])
        self.assertNotIn("totalCalories", by_day["2026-03-02"]["payload"], "resting energy alone is not a day's burn")
        self.assertNotIn("activeCalories", by_day["2026-03-02"]["payload"])

    def test_a_day_with_nothing_to_count_is_skipped_not_written_as_zero(self):
        result = self.run_import(document(days=[{"day": "2026-03-04", "restingKcal": 1700}]))
        self.assertEqual((result["read"], result["skipped"]), (0, 1))
        self.assertEqual(self.entries(domain="activity"), [])

    def test_weight_body_fat_pressure_and_workouts_keep_their_ids_and_name_who_wrote_them(self):
        self.run_import(document(
            weights=[{"id": "W-1", "at": "2026-03-04T12:05:00Z", "kg": 80.5, "via": "Withings"}],
            bodyFat=[{"id": "F-1", "at": "2026-03-04T12:05:00Z", "fraction": 0.1875, "via": "Withings"}],
            bloodPressure=[{"id": "B-1", "at": "2026-03-04T13:00:00Z", "systolic": 121, "diastolic": 79, "via": "OMRON connect"}],
            workouts=[{"id": "K-1", "at": "2026-03-04T22:00:00Z", "activity": "running", "durationSeconds": 1800.4, "activeKcal": 310.26,
                       "meters": 5012.34, "via": "Apple Watch"}]))
        weight, = self.entries(domain="weight")
        self.assertEqual((weight["type"], weight["externalId"], weight["payload"], weight["source"]),
                         ("weigh_in", "weight:W-1", {"weightKg": 80.5, "via": "Withings"}, "apple_health"))
        self.assertEqual((weight["day"], weight["occurredAt"]), ("2026-03-04", "2026-03-04T07:05:00-05:00"))
        fat, = self.entries(domain="body_measurement")
        self.assertEqual((fat["externalId"], fat["payload"]), ("body_fat:F-1", {"fatRatioPct": 18.75, "via": "Withings"}))
        pressure, = self.entries(domain="blood_pressure")
        self.assertEqual((pressure["externalId"], pressure["payload"]), ("bp:B-1", {"systolic": 121.0, "diastolic": 79.0, "via": "OMRON connect"}))
        workout, = self.entries(domain="workout")
        self.assertEqual((workout["type"], workout["externalId"], workout["day"]), ("session", "workout:K-1", "2026-03-04"))
        self.assertEqual(workout["payload"], {"activity": "running", "durationSeconds": 1800, "calories": 310.3, "distanceMeters": 5012.3, "via": "Apple Watch"})

    def test_a_workout_without_energy_or_distance_does_not_invent_them(self):
        self.run_import(document(workouts=[{"id": "K-2", "at": "2026-03-04T22:00:00Z", "activity": "yoga", "durationSeconds": 900, "via": "Apple Watch"}]))
        self.assertEqual(self.entries(domain="workout")[0]["payload"], {"activity": "yoga", "durationSeconds": 900, "via": "Apple Watch"})

    def test_a_night_is_one_period_by_the_day_it_ended_with_its_stages_added_up(self):
        self.run_import(document(sleep=OURA_NIGHT + NAP))
        night, = self.entries(domain="sleep")
        self.assertEqual((night["day"], night["type"], night["externalId"]), ("2026-03-04", "period", "sleep:2026-03-04"))
        self.assertEqual(night["payload"], {
            "sleepType": "long_sleep", "bedtimeStart": "2026-03-03T23:00:00-05:00", "bedtimeEnd": "2026-03-04T07:00:00-05:00",
            "totalSleepSeconds": 7.5 * 3600, "timeInBedSeconds": 8 * 3600, "deepSleepSeconds": 3600, "remSleepSeconds": 2 * 3600,
            "lightSleepSeconds": 4.5 * 3600, "awakeSeconds": 1800, "via": "Oura"})
        summary = health.day_summary(health.standing(self.root)[0], "2026-03-04")["sleep"]
        self.assertEqual((summary["totalSleepSeconds"], summary["mainSleepSeconds"]), (27000, 27000), "the nap is not added to the night")

    def test_when_two_apps_wrote_the_night_the_one_with_most_sleep_is_named_and_they_are_not_added(self):
        watch = [seg("04T00:10", "04T06:10", "asleep", via="Apple Watch")]
        self.run_import(document(sleep=OURA_NIGHT + watch))
        night, = self.entries(domain="sleep")
        self.assertEqual((night["payload"]["via"], night["payload"]["totalSleepSeconds"]), ("Oura", 27000))
        self.run_import(document(sleep=[seg("03T23:00", "04T03:00", "core")] + watch))
        night, = self.entries(domain="sleep")
        self.assertEqual((night["payload"]["via"], night["payload"]["totalSleepSeconds"]), ("Apple Watch", 6 * 3600), "restated with the app that now has more")
        self.assertNotIn("deepSleepSeconds", night["payload"], "an app that gives no stages claims none")
        self.assertNotIn("awakeSeconds", night["payload"])

    def test_overlapping_samples_count_once_and_in_bed_alone_is_not_sleep(self):
        self.run_import(document(sleep=[seg("04T00:00", "04T06:00", "inBed"), seg("04T01:00", "04T05:00", "asleep"), seg("04T03:00", "04T07:00", "asleep")]))
        night, = self.entries(domain="sleep")
        self.assertEqual((night["payload"]["totalSleepSeconds"], night["payload"]["timeInBedSeconds"]), (6 * 3600, 7 * 3600))
        self.run_import(document(sleep=[seg("02T00:00", "02T06:00", "inBed")]))
        self.assertEqual([e["day"] for e in self.entries(domain="sleep")], ["2026-03-04"])

    def test_sleeps_more_than_two_hours_apart_are_separate_and_the_longest_names_the_day(self):
        self.run_import(document(sleep=[seg("04T01:00", "04T05:00", "core"), seg("04T05:30", "04T06:00", "awake"), seg("04T06:00", "04T07:00", "core"),
                                        seg("04T13:00", "04T14:00", "core")]))
        night, = self.entries(domain="sleep")
        self.assertEqual(night["payload"]["totalSleepSeconds"], 5 * 3600, "wakings inside a night stay in it, and the afternoon is another sleep")

    def test_a_night_the_window_cut_short_is_not_written(self):
        self.run_import(document(fromDay="2026-03-04", sleep=[seg("02T22:00", "03T06:00", "core")]))
        self.assertEqual(self.entries(domain="sleep"), [], "it ended before the window's first day, so all of it may not have been read")
        self.run_import(document(fromDay="2026-03-04", sleep=[seg("03T22:00", "04T06:00", "core")]))
        self.assertEqual([e["day"] for e in self.entries(domain="sleep")], ["2026-03-04"], "a night that ends on the first day was read whole")
        self.run_import(document(fromDay="2026-03-04", sleep=[seg("04T22:00", "05T06:00", "core")]))
        self.assertEqual([e["day"] for e in self.entries(domain="sleep")], ["2026-03-04", "2026-03-05"])

    def test_importing_the_same_document_again_changes_nothing_and_a_changed_day_is_restated(self):
        doc = document(days=[{"day": "2026-03-04", "activeKcal": 500, "restingKcal": 1700, "steps": 8000}], sleep=OURA_NIGHT,
                       weights=[{"id": "W-1", "at": "2026-03-04T12:05:00Z", "kg": 80.5, "via": "Withings"}])
        first = self.run_import(doc)
        self.assertEqual((first["created"], first["unchanged"], first["skipped"]), (3, 0, 0))
        again = self.run_import(doc, now=NOW.replace(hour=10))
        self.assertEqual((again["created"], again["revised"], again["unchanged"]), (0, 0, 3))
        doc["days"][0]["steps"] = 9500
        changed = self.run_import(doc)
        self.assertEqual((changed["created"], changed["revised"], changed["unchanged"]), (0, 1, 2))
        self.assertEqual(self.entries(domain="activity")[0]["payload"]["steps"], 9500)
        self.assertEqual(len(self.entries()), 3)

    def test_the_owner_removing_an_imported_entry_is_kept(self):
        doc = document(weights=[{"id": "W-1", "at": "2026-03-04T12:05:00Z", "kg": 80.5, "via": "Withings"}])
        self.run_import(doc)
        with health.Log(self.root, ZONE, NOW) as log:
            log.remove(self.entries(domain="weight")[0]["id"])
        self.assertEqual(self.run_import(doc)["removed"], 1)
        self.assertEqual(self.entries(domain="weight"), [])

    def test_records_the_log_refuses_or_cannot_read_are_skipped_and_counted_and_the_run_succeeds(self):
        result = self.run_import(document(
            weights=[{"id": "W-1", "at": "2026-03-04T12:05:00Z", "kg": 0, "via": "Scale"}, {"id": "W-2", "at": "2026-03-04T12:06:00Z", "kg": 79.9, "via": "Scale"},
                     {"id": "W-3", "at": "not a time", "kg": 80, "via": "Scale"}, {"id": "W-4", "at": "2026-03-04T12:07:00Z", "kg": "80", "via": "Scale"},
                     "garbage", {"at": "2026-03-04T12:08:00Z", "kg": 80, "via": "Scale"}, {"id": "W 5", "at": "2026-03-04T12:08:00Z", "kg": 80, "via": "Scale"}],
            days=[{"day": "2026-03-04", "activeKcal": 99999, "steps": 10}, {"day": "March fourth", "steps": 10}],
            sleep=[{"start": "x", "end": "y", "stage": "core", "via": "Oura"}, {"start": "2026-03-04T01:00:00-05:00", "end": "2026-03-04T00:00:00-05:00", "stage": "core", "via": "Oura"}]))
        self.assertEqual((result["read"], result["created"], result["skipped"]), (3, 1, 10))
        self.assertEqual([e["payload"]["weightKg"] for e in self.entries(domain="weight")], [79.9])
        self.assertEqual(len(result["skippedFirst"]), 5)
        self.assertNotIn("80", json.dumps(result), "a skipped record's values are not repeated")

    def test_a_time_zone_the_document_names_decides_the_day_and_a_bad_one_falls_back(self):
        sample = [{"id": "W-1", "at": "2026-03-05T03:30:00Z", "kg": 80.5, "via": "Withings"}]
        self.run_import(document(timeZone="Asia/Tokyo", weights=sample))
        self.assertEqual(self.entries(domain="weight")[0]["day"], "2026-03-05")
        with tempfile.TemporaryDirectory() as other:
            self.root = Path(other)
            self.run_import(document(timeZone="Nowhere/Land", weights=sample))
            self.assertEqual(self.entries(domain="weight")[0]["day"], "2026-03-04", "the instance's zone")

    def test_the_state_file_says_it_ran_and_holds_nothing_about_the_owner(self):
        state = self.root / "operations" / "state" / "health" / "apple_health.json"
        self.assertFalse(state.exists())
        self.run_import(document(weights=[{"id": "W-1", "at": "2026-03-04T12:05:00Z", "kg": 80.5, "via": "Withings"}]))
        self.assertEqual(json.loads(state.read_text()), {"lastImportAt": "2026-03-05T09:00:00-05:00"})
        self.assertEqual(oct(state.stat().st_mode & 0o777), "0o600")


class AppSent(unittest.TestCase):
    """The committed fixture is what the iPhone app's own encoder wrote (HumanwareKit's AppleHealthTests checks it byte for byte)."""

    def test_the_document_the_app_encodes_is_the_document_the_importer_reads(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            result = apple_health.run(Path(__file__).resolve().parent / "apple-health.fixture.json", root, ZONE, datetime(2026, 12, 22, 10, 0, tzinfo=ZONE))
            self.assertEqual((result["read"], result["created"], result["skipped"]), (7, 7, 0))
            by_domain = {e["domain"]: e for e in health.standing(root)[0]}
            activity = [e for e in health.standing(root)[0] if e["domain"] == "activity"]
            self.assertEqual([(e["day"], e["payload"]["steps"]) for e in activity], [("2026-12-21", 8120), ("2026-12-22", 900)])
            self.assertEqual(activity[0]["payload"]["totalCalories"], round(512.5 + 1710.25, 1))
            self.assertNotIn("totalCalories", activity[1]["payload"], "a day with steps and nothing else burned nothing known")
            self.assertEqual(by_domain["body_measurement"]["payload"]["fatRatioPct"], 18.7)
            self.assertEqual((by_domain["sleep"]["day"], by_domain["sleep"]["payload"]["totalSleepSeconds"], by_domain["sleep"]["payload"]["timeInBedSeconds"]), ("2026-12-21", 7200, 9000))
            self.assertEqual((by_domain["workout"]["payload"]["activity"], by_domain["blood_pressure"]["payload"]["systolic"], by_domain["weight"]["payload"]["via"]),
                             ("running", 121.0, "Withings"))


class Command(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        os.environ["HUMANWARE_DATA_ROOT"] = str(self.root / "data")
        self.addCleanup(os.environ.pop, "HUMANWARE_DATA_ROOT", None)
        self.file = self.root / "doc.health"

    def main(self, *argv):
        out = io.StringIO()
        code = apple_health.main(list(argv), stdout=out, now=NOW)
        return code, out.getvalue()

    def test_import_prints_one_json_line_of_counts(self):
        self.file.write_text(json.dumps(document(weights=[{"id": "W-1", "at": "2026-03-04T12:05:00Z", "kg": 80.5, "via": "Withings"}])))
        code, out = self.main("--tz", "America/New_York", "import", str(self.file))
        self.assertEqual(code, 0)
        self.assertEqual(len(out.strip().splitlines()), 1)
        self.assertEqual(json.loads(out), {"provider": "apple_health", "read": 1, "created": 1, "revised": 0, "unchanged": 0, "removed": 0, "skipped": 0})

    def test_a_file_that_is_not_a_document_fails_and_writes_nothing(self):
        for body in ("not json", json.dumps({"schema": "something-else"}), json.dumps([1, 2])):
            self.file.write_text(body)
            self.assertEqual(self.main("--tz", "America/New_York", "import", str(self.file))[0], 1, body)
        self.assertEqual(self.main("--tz", "America/New_York", "import", str(self.root / "missing.health"))[0], 1)
        with patch.dict(os.environ):
            os.environ.pop("HUMANWARE_TIME_ZONE", None)
            os.environ.pop("TZ", None)
            self.assertEqual(self.main("import", str(self.file))[0], 1, "no time zone")
        self.assertFalse((self.root / "data" / "operations").exists(), "a run that failed is not recorded as having run")


if __name__ == "__main__":
    unittest.main()
