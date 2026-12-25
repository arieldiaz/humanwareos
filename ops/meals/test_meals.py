"""Tests for the meal log. Made-up meals only; nothing here is anyone's diet."""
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
import meals  # noqa: E402

ZONE = "America/Los_Angeles"
NOON = datetime(2026, 3, 4, 12, 30, tzinfo=ZoneInfo(ZONE))
EGGS = {"name": "Scrambled eggs", "amount": "2 large", "kcal": 180, "proteinG": 12.6, "carbsG": 1.2, "fatG": 13.4, "sodiumMg": 190}
TOAST = {"name": "Sourdough toast", "amount": "1 slice", "kcal": 120, "proteinG": 4, "carbsG": 23, "fatG": 1, "fiberG": 1.1}
BREAKFAST = {"eatenAt": "2026-03-04T16:05:00Z", "kind": "meal", "title": "Eggs and toast", "items": [EGGS, TOAST],
             "confidence": "medium", "assumptions": "Butter not counted", "captureId": "a" * 32, "model": "test-model"}
LATTE = {"eatenAt": "2026-03-04T10:15:00", "kind": "drink", "title": "Oat latte", "confidence": "high",
         "items": [{"name": "Oat milk latte", "amount": "12 oz", "kcal": 150, "proteinG": 3, "carbsG": 19, "fatG": 7, "caffeineMg": 130}]}


class MealLog(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.root = Path(self.dir.name)
        os.environ["HUMANWARE_DATA_ROOT"] = self.dir.name
        self.addCleanup(os.environ.pop, "HUMANWARE_DATA_ROOT", None)

    def run_tool(self, *argv, body=None, now=NOON, code=0):
        out = io.StringIO()
        status = meals.main(["--tz", ZONE, *argv], stdin=io.StringIO(json.dumps(body) if body is not None else ""), stdout=out, now=now)
        self.assertEqual(status, code, out.getvalue())
        return json.loads(out.getvalue()) if status == 0 else None

    def test_an_entry_is_totalled_by_code_and_filed_under_the_owners_local_day(self):
        result = self.run_tool("add", body=BREAKFAST)
        entry = result["entry"]
        self.assertRegex(entry["id"], r"^meal-[0-9a-f]{10}$")
        self.assertEqual(entry["eatenAt"], "2026-03-04T08:05:00-08:00")
        self.assertEqual(entry["day"], "2026-03-04")
        self.assertEqual(entry["totals"], {"kcal": 300.0, "proteinG": 16.6, "carbsG": 24.2, "fatG": 14.4, "fiberG": 1.1, "sodiumMg": 190.0})
        self.assertEqual(entry["source"], {"captureId": "a" * 32, "thread": None})
        self.assertEqual(entry["estimator"], {"model": "test-model"})
        self.run_tool("add", body=LATTE)
        day = self.run_tool("day", "2026-03-04")
        self.assertEqual([e["title"] for e in day["entries"]], ["Eggs and toast", "Oat latte"])
        self.assertEqual(day["totals"], {"kcal": 450.0, "proteinG": 19.6, "carbsG": 43.2, "fatG": 21.4, "fiberG": 1.1, "sodiumMg": 190.0, "caffeineMg": 130.0})
        self.assertEqual(self.run_tool("day")["count"], 2, "today is the default day")
        files = sorted(p.name for p in (self.root / "evidence/health/events").glob("*.jsonl"))
        self.assertEqual(files, ["2026-03.jsonl"])
        self.assertEqual(oct((self.root / "evidence/health/events/2026-03.jsonl").stat().st_mode & 0o777), "0o600")

    def test_a_late_night_meal_belongs_to_the_local_day_it_was_eaten(self):
        late = {**LATTE, "eatenAt": "2026-03-04T07:30:00Z"}  # 23:30 the evening before, locally
        self.assertEqual(self.run_tool("add", body=late)["entry"]["day"], "2026-03-03")
        self.assertEqual(self.run_tool("day", "yesterday")["count"], 1)

    def test_a_capture_is_logged_once_and_corrected_by_revision(self):
        first = self.run_tool("add", body=BREAKFAST)["entry"]
        self.run_tool("add", body=BREAKFAST, code=2)
        self.assertEqual(self.run_tool("day")["count"], 1, "a turn that ran twice logged one meal")
        revised = self.run_tool("revise", first["id"], body={**{k: v for k, v in BREAKFAST.items() if k != "captureId"}, "items": [EGGS, TOAST, TOAST], "confidence": "high"})
        self.assertEqual(revised["entry"]["id"], first["id"])
        self.assertEqual(revised["entry"]["source"]["captureId"], "a" * 32, "where it came from carries over")
        self.assertEqual(revised["day"]["totals"]["kcal"], 420.0)
        indexed = meals.health.sql(self.root, "SELECT entries, kcal FROM food_day")
        self.assertEqual(indexed, {"rows": [{"entries": 1, "kcal": 420.0}]})
        lines = (self.root / "evidence/health/events/2026-03.jsonl").read_text().splitlines()
        self.assertEqual([json.loads(line)["event"] for line in lines], ["logged", "revised"], "the first estimate is still on file")
        self.run_tool("revise", "meal-0000000000", body=BREAKFAST, code=2)

    def test_removal_is_a_new_line_and_empties_the_day(self):
        entry = self.run_tool("add", body=LATTE)["entry"]
        removed = self.run_tool("remove", entry["id"])
        self.assertEqual(removed["day"], {"day": "2026-03-04", "totals": {"kcal": 0, "proteinG": 0, "carbsG": 0, "fatG": 0}, "count": 0})
        self.run_tool("remove", entry["id"], code=2)
        self.assertEqual(len((self.root / "evidence/health/events/2026-03.jsonl").read_text().splitlines()), 2)

    def test_a_range_gives_each_day_including_empty_ones(self):
        self.run_tool("add", body=LATTE)
        days = self.run_tool("range", "2026-03-03", "today")["days"]
        self.assertEqual([(d["day"], d["count"], d["totals"]["kcal"]) for d in days], [("2026-03-03", 0, 0), ("2026-03-04", 1, 150.0)])
        self.run_tool("range", "2026-03-05", "2026-03-04", code=2)

    def test_entries_the_log_cannot_trust_are_refused_and_nothing_is_written(self):
        bad = [
            {**LATTE, "items": []},
            {**LATTE, "items": [{"name": "Latte", "kcal": 150, "proteinG": 3, "carbsG": 19}]},
            {**LATTE, "items": [{**LATTE["items"][0], "kcal": -5}]},
            {**LATTE, "items": [{**LATTE["items"][0], "kcal": "150"}]},
            {**LATTE, "items": [{**LATTE["items"][0], "kcal": 20_000}]},
            {**LATTE, "items": [{**LATTE["items"][0], "calories": 150}]},
            {**LATTE, "totals": {"kcal": 1}},
            {**LATTE, "kind": "feast"},
            {**LATTE, "confidence": "certain"},
            {**LATTE, "title": " "},
            {**LATTE, "eatenAt": "breakfast time"},
            {**LATTE, "eatenAt": "2026-03-05T09:00:00"},
            {**LATTE, "eatenAt": "0001-01-01T09:00:00"},
            {**LATTE, "eatenAt": "2025-03-01T09:00:00"},
            {k: v for k, v in LATTE.items() if k != "eatenAt"},
            [LATTE],
        ]
        for body in bad:
            self.run_tool("add", body=body, code=2)
        self.assertEqual(self.run_tool("day")["count"], 0)
        self.assertFalse(list((self.root / "evidence/health/events").glob("*.jsonl")))

    def test_a_line_cut_short_by_a_crash_is_counted_and_costs_nothing_else(self):
        first = self.run_tool("add", body=LATTE)["entry"]
        log = self.root / "evidence/health/events/2026-03.jsonl"
        with log.open("a") as handle:
            handle.write('{"schemaVersion":1,"event":"logged","id":"meal-torn","recordedAt":"2026-03-04T12:3')
        day = self.run_tool("day")
        self.assertEqual((day["count"], day["unreadableLines"]), (1, 1), "the day still reads, and says a line is damaged")
        added = self.run_tool("add", body=BREAKFAST)
        self.assertEqual((added["day"]["count"], added["unreadableLines"]), (2, 1), "the next entry is not joined onto the torn line")
        self.assertEqual([json.loads(line)["id"] for line in log.read_text().splitlines() if line.endswith("}")][-1], added["entry"]["id"])
        log.write_text(log.read_text() + '"just a string"\n{"event":"exploded","id":"x"}\n')
        self.assertEqual(self.run_tool("remove", first["id"])["unreadableLines"], 3)

    def test_a_revision_cannot_take_another_entrys_capture(self):
        self.run_tool("add", body=BREAKFAST)
        latte = self.run_tool("add", body=LATTE)["entry"]
        self.run_tool("revise", latte["id"], body={**LATTE, "captureId": "a" * 32}, code=2)
        self.assertEqual(self.run_tool("revise", latte["id"], body={**LATTE, "captureId": "b" * 32})["entry"]["source"]["captureId"], "b" * 32)

    def test_the_time_zone_and_data_root_must_be_named(self):
        self.assertEqual(meals.main(["--tz", "Mars/Olympus", "day"], stdout=io.StringIO()), 2)
        os.environ.pop("HUMANWARE_DATA_ROOT")
        self.assertEqual(meals.main(["--tz", ZONE, "day"], stdout=io.StringIO()), 2)


if __name__ == "__main__":
    unittest.main()
