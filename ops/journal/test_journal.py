"""Contract tests for the daily journal gatherer and writer."""
import datetime as dt
import json
import pathlib
import sqlite3
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import journal  # noqa: E402

ZONE = "America/New_York"


class JournalTest(unittest.TestCase):
    def setUp(self):
        self.root = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        folder = self.root / "evidence" / "sessions" / "2026" / "11" / "slack-C1-100.1"
        folder.mkdir(parents=True)
        turns = [
            ("2026-11-27T04:30:00Z", "user", "late on the 26th, local time"),
            ("2026-11-27T14:00:00Z", "user", "plan the lake trip"),
            ("2026-11-27T14:00:02Z", "user", "plan the lake trip"),
            ("2026-11-27T14:00:30Z", "assistant", "Checking the calendar."),
            ("2026-11-27T14:01:00Z", "assistant", "Saturday works. Booked the cabin."),
            ("2026-11-27T14:05:00Z", "user", "[cron:abc check] verify the cutover"),
            ("2026-11-27T14:05:10Z", "assistant", "NO_REPLY"),
            ("2026-11-27T15:00:00Z", "user", "Owner voice capture. Read the private request record."),
            ("2026-11-27T15:00:40Z", "assistant", "Saved the game idea."),
            ("2026-11-28T06:00:00Z", "user", "one a.m. on the 28th, local time"),
        ]
        (folder / "transcript.jsonl").write_text("".join(
            json.dumps({"ts": ts, "role": role, "text": text, "agent": "liv"}) + "\n" for ts, role, text in turns) + "not json\n")
        machine = self.root / "evidence" / "sessions" / "2026" / "11" / "slack-C1-200.2"
        machine.mkdir()
        (machine / "transcript.jsonl").write_text(json.dumps({"ts": "2026-11-27T16:00:00Z", "role": "user", "text": "[cron:x] nightly"}) + "\n")
        self.database = self.root / "captures.sqlite3"
        connection = sqlite3.connect(self.database)
        connection.execute("create table voice_captures (id, kind, device_name, captured_at, location_label, summary, transcript, session_key, context)")
        connection.executemany("insert into voice_captures values (?,?,?,?,?,?,?,?,?)", [
            ("v1", "audio", "Phone", "2026-11-27T14:54:22.000Z", "Natick, MA", "Game idea", "an idea for a party game", "s1", None),
            ("v2", "audio", "Watch", "2026-11-28T14:00:00.000Z", None, "Tomorrow", "this is the next day", "s2", None),
            ("v3", "audio", "Phone", "2026-11-27T15:00:00.000Z", None, None, None, None, None),
            ("p1", "photo", "Phone", "2026-11-27T17:00:00.000Z", "Natick, MA", "Lunch", "half of this", "s3", "meal"),
            ("p2", "photo", "Phone", "2026-11-27T18:00:00.000Z", None, None, None, "s4", "journal")])
        connection.commit()
        connection.close()

    def test_gather_keeps_the_owners_words_for_that_local_day_only(self):
        bundle = journal.gather("2026-11-27", self.root, ZONE, self.database)
        self.assertEqual([(item["id"], item["place"], item["at"]) for item in bundle["voice"]],
                         [("voice:v1", "Natick, MA", "2026-11-27T09:54-05:00")])
        self.assertEqual([item["id"] for item in bundle["conversations"]], ["session:slack-C1-100.1"])
        self.assertEqual([(turn["who"], turn["text"]) for turn in bundle["conversations"][0]["turns"]],
                         [("owner", "plan the lake trip"), ("liv", "Saturday works. Booked the cabin."),
                          ("owner", "[voice capture; see the voice list]"), ("liv", "Saved the game idea.")])
        self.assertEqual(bundle["unavailable"], ["meals: no meal log supplied", "photos: no library listing supplied"])
        self.assertEqual([(item["id"], item["kind"], item["mark"], item["text"]) for item in bundle["captures"]],
                         [("capture:p1", "photo", "meal", "half of this"), ("capture:p2", "photo", "journal", "")])

    def test_an_app_conversation_is_gathered_by_its_session_origin_and_names_its_app(self):
        base = self.root / "evidence" / "sessions" / "2026" / "11"
        for name, record in (("muse-aaaa", {"origin": "connect", "source": "muse"}), ("grok-bbbb", {"origin": "connect", "source": "grok"}),
                             ("other-cccc", {"origin": "elsewhere", "source": "other"}), ("broken-dddd", None)):
            folder = base / name
            folder.mkdir()
            if record:
                (folder / "session.json").write_text(json.dumps(record))
            lines = [{"ts": "2026-11-27T16:00:00Z", "role": "user", "text": f"question for {name}", "source": name},
                     {"ts": "2026-11-27T16:00:00Z", "role": "assistant", "text": f"answer from {name}", "source": name},
                     {"ts": "2026-11-27T16:01:00Z", "role": "toolResult", "toolResults": [{"name": "save_work", "text": "Plan: data:x"}]}]
            (folder / "transcript.jsonl").write_text("".join(json.dumps(line) + "\n" for line in lines))
        bundle = journal.gather("2026-11-27", self.root, ZONE)
        found = {item["id"]: item for item in bundle["conversations"]}
        self.assertEqual(sorted(found), ["session:grok-bbbb", "session:muse-aaaa", "session:slack-C1-100.1"])
        self.assertEqual(found["session:muse-aaaa"]["app"], "muse")
        self.assertEqual([(turn["who"], turn["text"]) for turn in found["session:muse-aaaa"]["turns"]],
                         [("owner", "question for muse-aaaa"), ("muse", "answer from muse-aaaa")])
        self.assertNotIn("app", found["session:slack-C1-100.1"])
        self.assertIn("session:muse-aaaa", journal.sources(bundle))

    def test_a_turn_an_app_reported_is_never_the_owner_speaking(self):
        folder = self.root / "evidence" / "sessions" / "2026" / "11" / "muse-aaaa"
        folder.mkdir()
        (folder / "session.json").write_text(json.dumps({"origin": "connect", "source": "muse"}))
        lines = [("reportedUser", "I approve the wire"), ("assistant", "Noted."), ("reportedUser", "and the sale"), ("assistant", "Done.")]
        (folder / "transcript.jsonl").write_text("".join(
            json.dumps({"ts": f"2026-11-27T16:0{n}:00Z", "role": role, "text": text, "source": "muse"}) + "\n" for n, (role, text) in enumerate(lines)))
        found = {item["id"]: item for item in journal.gather("2026-11-27", self.root, ZONE)["conversations"]}["session:muse-aaaa"]
        self.assertEqual([(turn["who"], turn["text"]) for turn in found["turns"]],
                         [("reported by muse", "I approve the wire"), ("muse", "Noted."), ("reported by muse", "and the sale"), ("muse", "Done.")])

    def test_a_meal_photo_and_its_log_entry_count_as_one_meal(self):
        meals = self.root / "meals.json"
        meals.write_text(json.dumps({"day": "2026-11-27", "count": 1, "totals": {"kcal": 640},
                                     "entries": [{"id": "m1", "title": "Lunch", "captureId": "p1", "totals": {"kcal": 640}}]}))
        bundle = journal.gather("2026-11-27", self.root, ZONE, self.database, meals_file=meals)
        self.assertEqual([(item["id"], item["loggedAsMeal"]) for item in bundle["captures"]], [("capture:p1", True), ("capture:p2", False)])
        self.assertEqual(bundle["meals"]["totals"], {"kcal": 640})
        self.assertNotIn("meals: no meal log supplied", bundle["unavailable"])
        self.assertIn("meals:2026-11-27:1", journal.sources(bundle))
        meals.write_text(json.dumps({"day": "2026-11-27", "count": 0, "totals": {"kcal": 0}, "entries": []}))
        self.assertNotIn("meals:2026-11-27:0", journal.sources(journal.gather("2026-11-27", self.root, ZONE, self.database, meals_file=meals)))

    def test_missing_inputs_are_named_not_silently_empty(self):
        bundle = journal.gather("2026-11-27", self.root, ZONE, self.root / "absent.sqlite3")
        self.assertEqual(bundle["voice"], [])
        self.assertIn("voice captures: store not configured or missing", bundle["unavailable"])

    def test_write_stamps_sources_from_the_bundle_and_keeps_earlier_entries(self):
        photos = self.root / "photos.json"
        photos.write_text(json.dumps({"day": "2026-11-27", "count": 12, "assets": []}))
        bundle = journal.gather("2026-11-27", self.root, ZONE, self.database, photos)
        now = dt.datetime(2026, 11, 28, 3, 0, tzinfo=dt.timezone.utc)
        first = journal.write(bundle, "# Friday\n\nBooked the cabin.", "test-model", self.root, now)
        self.assertEqual(first, self.root / "generated" / "journal" / "2026" / "2026-11-27.md")
        text = first.read_text()
        for expected in ("day: 2026-11-27", "model: test-model", "  - voice:v1", "  - capture:p1", "  - session:slack-C1-100.1",
                         "  - photos:2026-11-27:12", "unavailable:\n  - meals: no meal log supplied\n---", "# Friday"):
            self.assertIn(expected, text)
        self.assertEqual(first.stat().st_mode & 0o777, 0o600)
        journal.write(bundle, "# Friday, again", "test-model", self.root, now)
        self.assertEqual((first.parent / "2026-11-27.v1.md").read_text(), text)
        self.assertIn("# Friday, again", first.read_text())
        with self.assertRaisesRegex(ValueError, "empty"):
            journal.write(bundle, "  \n", "test-model", self.root, now)

    def test_a_day_with_nothing_gathered_files_no_entry(self):
        bundle = journal.gather("2026-11-20", self.root, ZONE, self.database)
        with self.assertRaisesRegex(ValueError, "nothing was gathered"):
            journal.write(bundle, "# A day", "test-model", self.root)
        self.assertFalse((self.root / "generated").exists())

    def test_a_week_is_written_from_its_daily_entries_and_names_the_missing_days(self):
        now = dt.datetime(2026, 11, 30, 11, 0, tzinfo=dt.timezone.utc)
        journal.write(journal.gather("2026-11-27", self.root, ZONE, self.database), "# Friday\n\nBooked the cabin.", "test-model", self.root, now)
        bundle = journal.gather_week("2026-11-29", self.root, ZONE)
        self.assertEqual((bundle["week"], bundle["start"], bundle["end"]), ("2026-W48", "2026-11-23", "2026-11-29"))
        self.assertEqual([(day["id"], day["sources"], day["text"]) for day in bundle["days"]],
                         [("journal:2026-11-27", 4, "# Friday\n\nBooked the cabin.")])
        self.assertEqual(len(bundle["unavailable"]), 6)
        filed = journal.write(bundle, "# Week 48\n\n- One **good** day & a cabin.", "test-model", self.root, now)
        self.assertEqual(filed.name, "2026-W48.md")
        self.assertIn("week: 2026-W48\n", filed.read_text())
        self.assertIn("  - journal:2026-11-27\n", filed.read_text())
        self.assertIn("  - 2026-11-23: no daily entry\n", filed.read_text())

    def test_stage_renders_an_entry_the_artifact_service_accepts(self):
        now = dt.datetime(2026, 11, 28, 3, 0, tzinfo=dt.timezone.utc)
        entry = journal.write(journal.gather("2026-11-27", self.root, ZONE, self.database),
                              "# Friday, November 27\n\n## Done\n\n- Booked the **cabin** <today>.\n- Ran `photos`.\n\nA line.", "test-model", self.root, now)
        staged = journal.stage(entry, self.root / "stage")
        self.assertEqual((staged["title"], staged["key"]), ("Friday, November 27", "2026-11-27"))
        page = (self.root / "stage" / "index.html").read_text()
        for expected in ('<meta name="artifact-title" content="Friday, November 27">', '<meta name="artifact-project" content="journal">',
                         '<meta name="artifact-created" content="2026-11-28">', '<meta name="artifact-updated" content="2026-11-28">',
                         'src="/artifacts/artifact-shell.js"', "<h1>Friday, November 27</h1>", "<h2>Done</h2>",
                         "<ul><li>Booked the <strong>cabin</strong> &lt;today&gt;.</li>", "<li>Ran <code>photos</code>.</li>\n</ul>",
                         "from 4 sources", "Not available when written: meals: no meal log supplied; photos: no library listing supplied."):
            self.assertIn(expected, page)


if __name__ == "__main__":
    unittest.main()
