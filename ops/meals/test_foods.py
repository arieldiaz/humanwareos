"""Tests for the food catalog. Made-up foods only; nothing here is anyone's pantry."""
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
import foods  # noqa: E402
import meals  # noqa: E402

ZONE = "America/Los_Angeles"
NOON = datetime(2026, 3, 4, 12, 30, tzinfo=ZoneInfo(ZONE))
OATS = {"name": "Rolled oats", "category": "grain", "basis": "reference",
        "per100g": {"kcal": 380, "proteinG": 13, "carbsG": 68, "fatG": 7, "fiberG": 10}}
# A label gives numbers for a serving; the catalog keeps the panel and works out 100 g.
POWDER = {"name": "Vanilla protein powder", "brand": "Northfield", "category": "supplement", "basis": "label",
          "aliases": ["my protein"], "servings": {"scoop": 32},
          "label": {"grams": 32, "kcal": 120, "proteinG": 24, "carbsG": 3, "fatG": 1.5, "sodiumMg": 140}, "captures": ["c" * 32]}
CUCUMBER = {"name": "Cucumber", "category": "vegetable", "basis": "reference", "per100g": {"kcal": 15, "proteinG": 0.7, "carbsG": 3.6, "fatG": 0.1}}
ONION = {"name": "Onion", "category": "vegetable", "basis": "reference", "per100g": {"kcal": 40, "proteinG": 1.1, "carbsG": 9.3, "fatG": 0.1}}
SALT = {"name": "Salt", "category": "seasoning", "basis": "reference", "per100g": {"kcal": 0, "proteinG": 0, "carbsG": 0, "fatG": 0, "sodiumMg": 38758}}
PICKLES = {"name": "House pickles", "aliases": ["my pickles"], "category": "vegetable",
           "components": [{"food": "cucumber", "grams": 800}, {"food": "onion", "grams": 180}, {"food": "salt", "grams": 20}]}


class FoodCatalog(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.root = Path(self.dir.name)
        os.environ["HUMANWARE_DATA_ROOT"] = self.dir.name
        self.addCleanup(os.environ.pop, "HUMANWARE_DATA_ROOT", None)
        self.log = self.root / "evidence/health/foods/events.jsonl"

    def run_tool(self, *argv, body=None, code=0, tool=foods):
        out = io.StringIO()
        argv = ["--tz", ZONE, *argv] if tool is meals else list(argv)
        status = tool.main(argv, stdin=io.StringIO(json.dumps(body) if body is not None else ""), stdout=out, now=NOON)
        self.assertEqual(status, code, out.getvalue())
        return json.loads(out.getvalue()) if status == 0 else None

    def lines(self):
        return self.log.read_text().splitlines()

    def pantry(self):
        for food in (CUCUMBER, ONION, SALT):
            self.run_tool("define", body=food)
        return self.run_tool("define", body=PICKLES)["food"]

    def test_an_ingredient_is_weighed_out_by_code_from_its_numbers_per_100_g(self):
        food = self.run_tool("define", body=OATS)["food"]
        self.assertEqual((food["id"], food["version"], food["kind"]), ("rolled-oats", 1, "ingredient"))
        item = self.run_tool("amount", "rolled oats", "--grams", "45")
        self.assertEqual(item, {"name": "Rolled oats", "amount": "45 g", "kcal": 171.0, "proteinG": 5.8, "carbsG": 30.6, "fatG": 3.1,
                                "fiberG": 4.5, "food": {"id": "rolled-oats", "version": 1, "grams": 45.0}})
        self.assertNotIn("sodiumMg", item, "a nutrient nobody gave is left out, not written as zero")
        self.assertEqual(oct(self.log.stat().st_mode & 0o777), "0o600")

    def test_a_label_is_kept_as_printed_and_turned_into_100_g(self):
        food = self.run_tool("define", body=POWDER)["food"]
        self.assertEqual(food["label"], {"grams": 32.0, "kcal": 120.0, "proteinG": 24.0, "carbsG": 3.0, "fatG": 1.5, "sodiumMg": 140.0})
        self.assertEqual(food["per100g"], {"kcal": 375.0, "proteinG": 75.0, "carbsG": 9.38, "fatG": 4.69, "sodiumMg": 437.5})
        scoop = self.run_tool("amount", "my protein", "--servings", "1")
        self.assertEqual({n: scoop[n] for n in ("kcal", "proteinG", "carbsG", "fatG", "sodiumMg")},
                         {"kcal": 120.0, "proteinG": 24.0, "carbsG": 3.0, "fatG": 1.5, "sodiumMg": 140.0}, "one serving gives the label back")
        self.assertEqual(scoop["amount"], "1 scoop (32 g)")
        self.assertEqual(self.run_tool("amount", "Northfield vanilla", "--grams", "10", code=2), None, "part of a name is not the name")
        # Numbers for a serving sent as if they were for 100 g would be believed by every later sum.
        dense = {"name": "Mystery", "basis": "label", "per100g": {"kcal": 500, "proteinG": 50, "carbsG": 40, "fatG": 30}}
        self.run_tool("define", body=dense, code=2)
        self.run_tool("define", body={**POWDER, "name": "Both", "aliases": [], "per100g": OATS["per100g"]}, code=2)
        self.assertEqual(len(self.lines()), 1, "a refusal writes nothing")

    def test_a_name_means_one_food_however_it_is_said(self):
        self.run_tool("define", body=POWDER)
        for said in ("vanilla-protein-powder", "Vanilla Protein Powder", "my vanilla protein powder", "My Protein", "protein"):
            self.assertEqual(self.run_tool("show", said)["food"]["id"], "vanilla-protein-powder", said)
        self.run_tool("define", body={**OATS, "aliases": ["protein"]}, code=2)
        self.run_tool("define", body={**OATS, "name": "Vanilla protein powder"}, code=2)
        self.run_tool("show", "whey", code=2)
        self.assertEqual([f["id"] for f in self.run_tool("find", "northfield", "supplement")["foods"]], ["vanilla-protein-powder"])
        self.run_tool("define", body=OATS)
        listed = self.run_tool("list", "--category", "grain")
        self.assertEqual((listed["count"], listed["foods"][0]["name"]), (1, "Rolled oats"))
        self.assertEqual(self.run_tool("list", "--brand", "northfield")["count"], 1)
        self.assertEqual(self.run_tool("list")["count"], 2)

    def test_a_recipe_is_a_ratio_and_gets_its_numbers_from_its_ingredients(self):
        recipe = self.pantry()
        self.assertEqual((recipe["kind"], recipe["yieldG"], recipe["servings"]), ("recipe", 1000.0, {"batch": 1000.0}))
        self.assertEqual(recipe["per100g"], {"kcal": 19.2, "proteinG": 0.76, "carbsG": 4.55, "fatG": 0.1, "sodiumMg": 775.16})
        self.assertEqual(recipe["components"][0], {"food": "cucumber", "name": "Cucumber", "grams": 800.0})
        item = self.run_tool("amount", "my pickles", "--grams", "150")
        self.assertEqual((item["kcal"], item["sodiumMg"]), (28.8, 1162.7))
        self.assertEqual(item["parts"], [{"id": "cucumber", "version": 1, "grams": 120.0}, {"id": "onion", "version": 1, "grams": 27.0},
                                         {"id": "salt", "version": 1, "grams": 3.0}], "the weight of each vegetable eaten is kept")
        self.assertEqual(self.run_tool("show", "cucumber")["usedIn"], ["house-pickles"])
        # What is left after cooking or draining weighs less than what went in.
        self.run_tool("revise", "house pickles", body={"yieldG": 500})
        self.assertEqual(self.run_tool("amount", "house pickles", "--grams", "150")["kcal"], 57.6)
        self.run_tool("define", body={"name": "Bad", "components": [{"food": "cucumber", "grams": 10}], "basis": "label"}, code=2)
        self.run_tool("define", body={"name": "Bad", "components": [{"food": "radish", "grams": 10}]}, code=2)

    def test_a_recipe_can_hold_a_recipe_but_never_itself(self):
        self.pantry()
        plate = self.run_tool("define", body={"name": "Pickle plate", "servings": {"plate": 250},
                                              "components": [{"food": "my pickles", "servings": 0.2}, {"food": "onion", "grams": 50}]})["food"]
        self.assertEqual(plate["yieldG"], 250.0)
        item = self.run_tool("amount", "pickle plate", "--servings", "2", "--serving", "plate")
        self.assertEqual(item["amount"], "2 plate (500 g)")
        self.assertEqual({p["id"]: p["grams"] for p in item["parts"]}, {"cucumber": 320.0, "onion": 172.0, "salt": 8.0}, "ingredients, not recipes")
        self.run_tool("revise", "house pickles", body={"components": [{"food": "cucumber", "grams": 800}, {"food": "pickle plate", "grams": 100}]}, code=2)
        self.run_tool("retire", "onion", code=2)
        self.run_tool("amount", "onion", "--servings", "1", code=2)
        self.run_tool("amount", "onion", code=2)

    def test_a_revision_is_a_new_version_and_nothing_is_edited(self):
        self.run_tool("define", body=POWDER)
        before = self.lines()
        revised = self.run_tool("revise", "my protein", body={"label": {"grams": 30, "kcal": 110, "proteinG": 25, "carbsG": 1, "fatG": 1}, "servings": {"scoop": 30}})
        self.assertEqual((revised["status"], revised["food"]["version"], revised["food"]["per100g"]["proteinG"]), ("revised", 2, 83.33))
        self.assertEqual(revised["food"]["brand"], "Northfield", "what a revision does not name carries over")
        self.assertEqual(self.lines()[:1], before, "the first definition is still on file")
        self.assertEqual(self.run_tool("revise", "my protein", body={"brand": "Northfield"})["status"], "unchanged")
        self.assertEqual(len(self.lines()), 2)
        self.assertEqual(self.run_tool("revise", "my protein", body={"brand": None})["food"]["brand"], None)
        self.run_tool("revise", "my protein", body={"components": [{"food": "my protein", "grams": 1}]}, code=2)
        self.run_tool("retire", "my protein")
        self.run_tool("show", "my protein", code=2)
        again = self.run_tool("define", body=POWDER)["food"]
        self.assertEqual(again["version"], 4, "a food defined again does not reuse a version a meal may point at")
        self.assertEqual([json.loads(line)["event"] for line in self.lines()], ["defined", "revised", "revised", "retired", "defined"])

    def test_a_refusal_writes_nothing_even_when_the_trouble_is_in_another_recipe(self):
        self.run_tool("define", body=CUCUMBER)
        self.run_tool("define", body={"name": "Slaw", "components": [{"food": "cucumber", "grams": 100}]})
        inner = "cucumber"
        for layer in range(1, 7):
            self.run_tool("define", body={"name": f"Layer {layer}", "components": [{"food": inner, "grams": 100}]})
            inner = f"layer {layer}"
        before = self.lines()
        # Layer 1 alone would be fine two deep; it is Layer 6 that could no longer be weighed out.
        self.run_tool("revise", "layer 1", body={"components": [{"food": "slaw", "grams": 100}]}, code=2)
        # 100 g that holds 15,000 kcal is a typo in the yield, and every meal after it would believe it.
        self.run_tool("define", body={"name": "Reduction", "components": [{"food": "cucumber", "grams": 1000}], "yieldG": 1}, code=2)
        self.run_tool("revise", "cucumber", body={"per100g": {"kcal": 10 ** 400, "proteinG": 0, "carbsG": 0, "fatG": 0}}, code=2)
        self.run_tool("define", body={**OATS, "servings": {"Cup": 80, "cup": 90}}, code=2)
        self.assertEqual(self.lines(), before)
        self.assertEqual(self.run_tool("list")["count"], 8)

    def test_new_numbers_for_a_labelled_food_say_how_they_are_known(self):
        self.run_tool("define", body=POWDER)
        numbers = {"per100g": {"kcal": 380, "proteinG": 78, "carbsG": 8, "fatG": 5}}
        self.run_tool("revise", "my protein", body=numbers, code=2)
        food = self.run_tool("revise", "my protein", body={**numbers, "basis": "estimate"})["food"]
        self.assertEqual((food["basis"], food.get("label"), food["per100g"]["proteinG"]), ("estimate", None, 78.0))

    def test_a_damaged_catalog_shows_what_is_broken_and_can_be_repaired(self):
        self.run_tool("define", body=CUCUMBER)
        self.run_tool("define", body={"name": "Slaw", "components": [{"food": "cucumber", "grams": 100}]})
        self.log.write_text(self.lines()[1] + "\n" + '{"schemaVersion":1,"event":"defined","id":"thin","version":1,"kind":"ingredient","name":"Thin"}\n')
        listed = self.run_tool("list")
        self.assertEqual((listed["count"], listed["unreadableLines"]), (1, 1), "a line that is not a whole food is passed over")
        self.assertEqual((listed["foods"][0]["per100g"], listed["foods"][0]["problem"]), (None, "slaw uses cucumber, which is not in the catalog"))
        self.run_tool("amount", "slaw", "--grams", "50", code=2)
        self.assertEqual(self.run_tool("define", body=OATS)["status"], "defined", "damage elsewhere does not block an unrelated food")
        self.run_tool("define", body=CUCUMBER)
        self.assertEqual(self.run_tool("amount", "slaw", "--grams", "50")["kcal"], 7.5)

    def test_a_torn_line_is_passed_over_and_reported(self):
        self.run_tool("define", body=OATS)
        with self.log.open("a") as handle:
            handle.write('{"schemaVersion":1,"event":"defined","id":"half')
        self.assertEqual(self.run_tool("define", body=CUCUMBER)["unreadableLines"], 1)
        listed = self.run_tool("list")
        self.assertEqual((listed["count"], listed["unreadableLines"]), (2, 1))

    def test_the_catalog_has_a_page_a_person_can_read(self):
        self.pantry()
        page = (self.root / "generated/health/foods/catalog.md").read_text()
        self.assertIn("Ingredients: 3. Recipes: 1. Every number is per 100 g.", page)
        self.assertIn("### vegetable", page)
        self.assertIn("| Cucumber |  | 15 | 0.7 | 3.6 | 0.1 |", page)
        self.assertIn("### House pickles", page)
        self.assertIn("| Cucumber | 800 | 80.0% |", page)
        (self.root / "generated/health/foods/catalog.md").unlink()
        self.assertEqual(self.run_tool("render")["count"], 4)
        self.assertEqual((self.root / "generated/health/foods/catalog.md").read_text(), page, "the page is rebuilt from the definitions alone")

    def test_a_meal_names_catalog_foods_by_weight_and_keeps_the_numbers_it_was_logged_with(self):
        self.pantry()
        self.run_tool("define", body=POWDER)
        lunch = {"eatenAt": "2026-03-04T19:05:00Z", "title": "Pickles and a shake", "confidence": "high", "captureId": "b" * 32,
                 "items": [{"food": "my pickles", "grams": 150}, {"food": "my protein", "servings": 1},
                           {"name": "Bread", "amount": "1 slice", "kcal": 120, "proteinG": 4, "carbsG": 23, "fatG": 1}]}
        entry = self.run_tool("add", body=lunch, tool=meals)["entry"]
        pickles, shake, bread = entry["items"]
        self.assertEqual((pickles["name"], pickles["amount"], pickles["kcal"]), ("House pickles", "150 g", 28.8))
        self.assertEqual(pickles["food"], {"id": "house-pickles", "version": 1, "grams": 150.0})
        self.assertEqual(len(pickles["parts"]), 3)
        self.assertEqual((shake["amount"], shake["proteinG"], shake["food"]["version"]), ("1 scoop (32 g)", 24.0, 1))
        self.assertNotIn("food", bread)
        self.assertEqual(entry["totals"]["kcal"], 268.8)
        # The catalog moves on; the meal that was eaten does not.
        self.run_tool("revise", "cucumber", body={"per100g": {"kcal": 30, "proteinG": 0.7, "carbsG": 3.6, "fatG": 0.1}})
        self.assertEqual(self.run_tool("day", tool=meals)["totals"]["kcal"], 268.8)
        restated = self.run_tool("revise", entry["id"], body={**{k: v for k, v in lunch.items() if k != "captureId"}, "items": [pickles, shake], "eatenAt": "2026-03-04T19:05:00Z"}, tool=meals)["entry"]
        self.assertEqual((restated["items"][0]["kcal"], restated["items"][0]["food"]["version"]), (28.8, 1), "a restated item keeps its numbers")
        fresh = self.run_tool("revise", entry["id"], body={**{k: v for k, v in lunch.items() if k != "captureId"}, "items": [{"food": "my pickles", "grams": 150}]}, tool=meals)["entry"]
        self.assertEqual(fresh["items"][0]["kcal"], 46.8, "an item named again is weighed out from the catalog as it stands")
        self.assertEqual(fresh["items"][0]["parts"][0], {"id": "cucumber", "version": 2, "grams": 120.0})

    def test_a_meal_that_names_a_food_the_catalog_lacks_is_refused(self):
        self.run_tool("define", body=OATS)
        meal = {"eatenAt": "2026-03-04T19:05:00Z", "title": "Porridge", "confidence": "high"}
        self.run_tool("add", body={**meal, "items": [{"food": "steel cut oats", "grams": 40}]}, tool=meals, code=2)
        self.run_tool("add", body={**meal, "items": [{"food": "rolled oats", "grams": 40, "kcal": 150}]}, tool=meals, code=2)
        self.run_tool("add", body={**meal, "items": [{"food": "rolled oats"}]}, tool=meals, code=2)
        self.run_tool("add", body={**meal, "items": [{"name": "Oats", "kcal": 1, "proteinG": 1, "carbsG": 1, "fatG": 1, "parts": []}]}, tool=meals, code=2)
        # A reference to the catalog is only ever the tool's own arithmetic: it cannot be typed in beside other numbers.
        forged = {"name": "Rolled oats", "amount": "40 g", "kcal": 9, "proteinG": 1, "carbsG": 1, "fatG": 1, "food": {"id": "rolled-oats", "version": 1, "grams": 40.0}}
        self.run_tool("add", body={**meal, "items": [forged]}, tool=meals, code=2)
        self.assertEqual(self.run_tool("day", tool=meals)["count"], 0)
        logged = self.run_tool("add", body={**meal, "items": [{"food": "Rolled Oats", "grams": 40}]}, tool=meals)
        self.assertEqual(logged["entry"]["totals"]["kcal"], 152.0)
        self.assertNotIn("catalogUnreadableLines", logged)
        item = logged["entry"]["items"][0]
        self.run_tool("revise", logged["entry"]["id"], body={**meal, "items": [{**item, "kcal": 9}]}, tool=meals, code=2)
        self.assertEqual(self.run_tool("revise", logged["entry"]["id"], body={**meal, "title": "Oats", "items": [item]}, tool=meals)["entry"]["totals"]["kcal"], 152.0)
        # A catalog line lost to a crash may have been a newer version of the food just used.
        with self.log.open("a") as handle:
            handle.write('{"schemaVersion":1,"event":"revised","id":"rolled-oats","ver')
        later = self.run_tool("add", body={**meal, "eatenAt": "2026-03-04T20:05:00Z", "items": [{"food": "rolled oats", "grams": 40}]}, tool=meals)
        self.assertEqual(later["catalogUnreadableLines"], 1)


if __name__ == "__main__":
    unittest.main()
