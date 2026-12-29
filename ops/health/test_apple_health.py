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
SWIFT_TYPES = Path(__file__).resolve().parents[2] / "surfaces/shared/HumanwareKit/Sources/HumanwareKit/HealthTypes.swift"
# A document exactly as the app build before the generic rows sent it (the fixture of main at 122a29e): none of the later fields.
OLDER_DOCUMENT = '{"bloodPressure":[{"at":"2026-12-21T13:00:00Z","diastolic":79,"id":"B-1","systolic":121,"via":"OMRON connect"}],"bodyFat":[{"at":"2026-12-21T12:05:00Z","fraction":0.187,"id":"F-1","via":"Withings"}],"days":[{"activeKcal":512.5,"day":"2026-12-21","restingKcal":1710.25,"steps":8120},{"day":"2026-12-22","steps":900}],"fromDay":"2026-12-09","generatedAt":"2026-12-22T14:20:00Z","schema":"humanware.apple-health/1","sleep":[{"end":"2026-12-21T06:00:00Z","stage":"core","start":"2026-12-21T04:00:00Z","via":"Oura"},{"end":"2026-12-21T06:30:00Z","stage":"inBed","start":"2026-12-21T06:00:00Z","via":"Oura"}],"timeZone":"America/New_York","toDay":"2026-12-22","weights":[{"at":"2026-12-21T12:05:00Z","id":"W-1","kg":80.5,"via":"Withings"}],"workouts":[{"activeKcal":310,"activity":"running","at":"2026-12-21T22:00:00Z","durationSeconds":1800,"id":"K-1","via":"Apple Watch"}]}'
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

    def test_heart_rates_without_distance_keep_equal_times_and_fractional_values(self):
        row = dict(id="gym", activity="strength training", at="2026-03-04T12:00:00-05:00", via="watch", durationSeconds=75)
        rates = [[0, 95.2], [45.125, 115.75], [45.125, 116], [90, 106]]
        rich = document(workouts=[dict(row, elapsedSeconds=90, heartRates=rates)])
        self.assertEqual(self.run_import(rich)["created"], 1)
        self.assertEqual(self.run_import(rich)["unchanged"], 1)
        self.assertEqual(self.run_import(document(workouts=[row]))["unchanged"], 1)
        for bad in ([], [[1]], [[0, True]], [[1, 123, 5]], [[10, 110], [5, 120]], [[76, 130]], [[1, 0]]):
            self.assertEqual(self.run_import(document(workouts=[dict(row, heartRates=bad)]))["skipped"], 1)
        self.assertEqual(self.entries(domain="workout")[0]["payload"]["heartRates"], rates)

    def test_timed_laps_survive_legacy_sync_and_bad_samples(self):
        row = dict(id="swim", activity="swimming", at="2026-03-04T12:00:00Z", via="watch", durationSeconds=60, meters=100)
        track = [[30, 50, 130], [75, 100]]
        self.run_import(document(workouts=[dict(row, track=track, elapsedSeconds=75, averageBpm=130)]))
        self.assertEqual(self.run_import(document(workouts=[row]))["unchanged"], 1)
        for bad in ([[30, 50], [25, 60]], [[30, 50], [45, 25]], [[30, 50, 999], [45, 60]], [[20, 20], [90, 100]]):
            self.assertEqual(self.run_import(document(workouts=[dict(row, track=bad)]))["skipped"], 1)
        self.assertEqual(self.entries(domain="workout")[0]["payload"]["track"], track)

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
            self.assertEqual((result["read"], result["created"], result["skipped"]), (15, 15, 0))
            by_domain = {e["domain"]: e for e in health.standing(root)[0]}
            activity = [e for e in health.standing(root)[0] if e["domain"] == "activity"]
            self.assertEqual([(e["day"], e["payload"]["steps"]) for e in activity], [("2026-12-21", 8120), ("2026-12-22", 900)])
            self.assertEqual(activity[0]["payload"]["totalCalories"], round(512.5 + 1710.25, 1))
            self.assertNotIn("totalCalories", activity[1]["payload"], "a day with steps and nothing else burned nothing known")
            self.assertEqual(by_domain["body_measurement"]["payload"]["fatRatioPct"], 18.7)
            self.assertEqual((by_domain["sleep"]["day"], by_domain["sleep"]["payload"]["totalSleepSeconds"], by_domain["sleep"]["payload"]["timeInBedSeconds"]), ("2026-12-21", 7200, 9000))
            self.assertEqual((by_domain["workout"]["payload"]["activity"], by_domain["blood_pressure"]["payload"]["systolic"], by_domain["weight"]["payload"]["via"]),
                             ("running", 121.0, "Withings"))


def metric_row(name="HeartRate", day="2026-03-04", unit="count/min", **numbers):
    return {"type": name, "day": day, "unit": unit, **(numbers or {"min": 48, "avg": 71.5, "max": 162, "last": 66})}


class EveryOtherMeasurement(unittest.TestCase):
    """The rows for every quantity and category type, the sparse samples and the records: written as `metric` entries."""

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        self.addCleanup(self.directory.cleanup)

    def run_import(self, doc, now=NOW):
        path = self.root / "incoming.health"
        path.write_text(json.dumps(doc))
        return apple_health.run(path, self.root, ZONE, now)

    def entries(self, **filters):
        rows, _ = health.standing(self.root, include_private=True)
        return [e for e in rows if all(e[k] == v for k, v in filters.items())]

    FULL = dict(
        metrics=[metric_row(), metric_row("StepCount", unit="count", sum=8120), metric_row("OxygenSaturation", unit="%", min=0.94, avg=0.965, max=0.99, last=0.97)],
        samples=[{"type": "LeanBodyMass", "id": "L-1", "at": "2026-03-04T12:05:00Z", "unit": "kg", "value": 62.1, "via": "Withings"},
                 {"type": "BloodAlcoholContent", "id": "A-1", "at": "2026-03-04T23:05:00Z", "unit": "%", "value": 0.0004, "via": "Breathalyzer"}],
        categories=[{"type": "AppleStandHour", "day": "2026-03-04", "value": 0, "count": 11, "seconds": 39600.0}],
        records=[{"type": "Electrocardiogram", "id": "E-1", "at": "2026-03-04T09:30:00Z", "numbers": {"classification": 1, "averageHeartRate": 68}, "via": "Apple Watch"}])

    def test_a_quantity_day_is_one_metric_entry_by_type_and_day_with_what_healthkit_gave(self):
        self.run_import(document(metrics=self.FULL["metrics"]))
        by_id = {e["externalId"]: e for e in self.entries(domain="metric")}
        heart = by_id["daily:HeartRate:2026-03-04"]
        self.assertEqual((heart["type"], heart["day"], heart["occurredAt"], heart["source"], heart["privacy"]),
                         ("daily", "2026-03-04", "2026-03-04T00:00:00-05:00", "apple_health", "normal"))
        self.assertEqual(heart["payload"], {"metric": "HeartRate", "unit": "count/min", "min": 48.0, "avg": 71.5, "max": 162.0, "last": 66.0, "via": "Apple Health"})
        self.assertEqual(by_id["daily:StepCount:2026-03-04"]["payload"], {"metric": "StepCount", "unit": "count", "sum": 8120.0, "via": "Apple Health"})
        self.assertEqual(by_id["daily:OxygenSaturation:2026-03-04"]["payload"]["avg"], 96.5, "HealthKit's fraction is percent in the log, as body fat is")

    def test_a_sparse_reading_keeps_its_writer_and_uuid_and_a_category_day_keeps_its_value(self):
        self.run_import(document(**self.FULL))
        by_id = {e["externalId"]: e for e in self.entries(domain="metric")}
        lean = by_id["sample:LeanBodyMass:L-1"]
        self.assertEqual((lean["type"], lean["day"], lean["occurredAt"], lean["payload"]),
                         ("sample", "2026-03-04", "2026-03-04T07:05:00-05:00", {"metric": "LeanBodyMass", "unit": "kg", "value": 62.1, "via": "Withings"}))
        self.assertEqual(by_id["sample:BloodAlcoholContent:A-1"]["payload"]["value"], 0.04)
        self.assertEqual(by_id["category:AppleStandHour:2026-03-04:0"]["payload"], {"metric": "AppleStandHour", "value": 0, "count": 11, "seconds": 39600.0, "via": "Apple Health"})
        self.assertEqual(by_id["record:Electrocardiogram:E-1"]["payload"], {"metric": "Electrocardiogram", "classification": 1.0, "averageHeartRate": 68.0, "via": "Apple Watch"})

    def test_sending_it_all_again_changes_nothing_and_a_restated_day_is_revised_not_added(self):
        doc = document(**self.FULL, weights=[{"id": "W-1", "at": "2026-03-04T12:05:00Z", "kg": 80.5, "via": "Withings"}])
        first = self.run_import(doc)
        self.assertEqual((first["read"], first["created"], first["skipped"]), (8, 8, 0))
        again = self.run_import(doc, now=NOW.replace(hour=10))
        self.assertEqual((again["created"], again["revised"], again["unchanged"]), (0, 0, 8))
        doc["metrics"][1]["sum"] = 9400
        changed = self.run_import(doc)
        self.assertEqual((changed["created"], changed["revised"], changed["unchanged"]), (0, 1, 7))
        self.assertEqual(self.entries(externalId="daily:StepCount:2026-03-04")[0]["payload"]["sum"], 9400.0)
        self.assertEqual(len(self.entries()), 8)

    def test_reproductive_and_mental_health_types_are_private_and_stay_out_of_every_view_unless_asked(self):
        self.run_import(document(
            categories=[{"type": "MenstrualFlow", "day": "2026-03-04", "value": 2, "count": 1, "seconds": 86400}, {"type": "AppleStandHour", "day": "2026-03-04", "value": 0, "count": 11, "seconds": 39600}],
            samples=[{"type": "BasalBodyTemperature", "id": "T-1", "at": "2026-03-04T11:00:00Z", "unit": "degC", "value": 36.5, "via": "Oura"}],
            records=[{"type": "StateOfMind", "id": "S-1", "at": "2026-03-04T15:00:00Z", "numbers": {"valence": 0.4, "kind": 1}, "via": "Health"}]))
        private = sorted(e["payload"]["metric"] for e in self.entries(privacy="private"))
        self.assertEqual(private, ["BasalBodyTemperature", "MenstrualFlow", "StateOfMind"])
        visible, _ = health.standing(self.root)
        self.assertEqual([e["payload"]["metric"] for e in visible], ["AppleStandHour"])
        self.assertEqual(health.day_summary(visible, "2026-03-04")["domains"], {"metric": 1})
        health.rebuild(self.root)
        index = health.sql(self.root, "SELECT payload FROM events")["rows"]
        self.assertEqual(len(index), 1, "the index never holds a private entry")
        self.assertNotIn("MenstrualFlow", json.dumps(index))
        self.assertEqual(len(health.standing(self.root, include_private=True)[0]), 4)
        again = self.run_import(document(categories=[{"type": "MenstrualFlow", "day": "2026-03-04", "value": 2, "count": 1, "seconds": 86400}]))
        self.assertEqual((again["created"], again["unchanged"]), (0, 1), "private entries are keyed and idempotent like the others")

    def test_every_private_name_is_a_type_the_app_reads(self):
        source = SWIFT_TYPES.read_text()
        for name in sorted(apple_health.PRIVATE):
            self.assertIn(f'"{name}"', source, f"{name} is private here but the app does not read it")

    def test_rows_the_log_cannot_use_are_skipped_and_counted(self):
        result = self.run_import(document(
            metrics=[metric_row(min=float("nan")), metric_row("Bad Name"), {"type": "HeartRate", "day": "2026-03-04", "unit": "count/min"},
                     metric_row(day="March 4"), metric_row("HeartRate", "2026-03-05", min=50, last=60)],
            samples=[{"type": "LeanBodyMass", "id": "bad id", "at": "2026-03-04T12:05:00Z", "unit": "kg", "value": 62, "via": "Withings"}],
            categories=[{"type": "AppleStandHour", "day": "2026-03-04", "value": 0.5, "count": 1, "seconds": 1},
                        {"type": "AppleStandHour", "day": "2026-03-04", "value": 0, "count": -1, "seconds": 1}],
            records=[{"type": "Electrocardiogram", "id": "E-9", "at": "2026-03-04T09:30:00Z", "numbers": {"via": 1}, "via": "Apple Watch"},
                     {"type": "Electrocardiogram", "id": "E-8", "at": "2026-03-04T09:30:00Z", "numbers": {}, "via": "Apple Watch"}]))
        self.assertEqual((result["read"], result["created"], result["skipped"]), (1, 1, 9))
        self.assertEqual([e["externalId"] for e in self.entries(domain="metric")], ["daily:HeartRate:2026-03-05"])

    def test_a_document_from_the_older_app_still_imports_to_the_same_seven_entries(self):
        old = json.loads(OLDER_DOCUMENT)
        for field in ("metrics", "samples", "categories", "records"):
            self.assertNotIn(field, old)
        result = self.run_import(old, now=datetime(2026, 12, 22, 10, 0, tzinfo=ZONE))
        self.assertEqual((result["read"], result["created"], result["skipped"]), (7, 7, 0))
        self.assertEqual(sorted(e["externalId"] for e in self.entries()),
                         ["activity:2026-12-21", "activity:2026-12-22", "body_fat:F-1", "bp:B-1", "sleep:2026-12-21", "weight:W-1", "workout:K-1"])
        self.assertEqual(self.entries(domain="metric"), [])

    def test_what_a_weigh_in_from_any_time_arrives_as(self):
        self.run_import(document(fromDay="2026-02-20", weights=[{"id": "W-OLD", "at": "2019-05-01T12:05:00Z", "kg": 91.2, "via": "Withings"}]))
        old, = self.entries(domain="weight")
        self.assertEqual((old["day"], old["payload"]["weightKg"]), ("2019-05-01", 91.2))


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
