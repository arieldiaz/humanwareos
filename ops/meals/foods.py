#!/usr/bin/env python3
"""The food catalog: the owner's ingredients and recipes, with their numbers per 100 g.

An ingredient carries its nutrition per 100 g, read from a label or looked up. A recipe
is a ratio of catalog foods and gets its numbers from them. Either can be named in the
meal log by weight or by a named serving, and the amount is arithmetic done here, never a
model's. Definitions are append-only: a revision is a new line with the next version, and
a meal keeps the numbers it was logged with. README.md beside this file has the commands.
Standard library only.
"""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import fcntl
import json
import os
from pathlib import Path
import re
import sys
import unicodedata

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "health"))
import health  # noqa: E402

SCHEMA_VERSION = 1
EVENTS = ("defined", "revised", "retired")
KINDS = ("ingredient", "recipe")
# How an ingredient's numbers are known: read off its label, taken from a reference table, or estimated.
BASIS = ("label", "reference", "estimate")
NUTRIENTS = health.NUTRIENTS
REQUIRED = health.REQUIRED_NUTRIENTS
# The most 100 g of anything can hold; every nutrient not named here is in grams, so at most 100.
PER_100G_LIMITS = {"kcal": 900, "sodiumMg": 40_000, "caffeineMg": 100_000, "waterMl": 100}
DEFINABLE = ("name", "brand", "category", "aliases", "basis", "per100g", "label", "components", "yieldG",
             "servings", "captures", "note")
SLUG = re.compile(r"^[a-z0-9]+(?:-[a-z0-9]+)*$")
MAX_DEPTH = 6
FoodError = health.HealthError
text = health.text
number = health.number


def log_path(root: Path) -> Path:
    return root / "evidence" / "health" / "foods" / "events.jsonl"


def view_path(root: Path) -> Path:
    return root / "generated" / "health" / "foods" / "catalog.md"


def key(value: str) -> str:
    """How a name is matched: case, punctuation and a leading "my" do not matter."""
    words = re.sub(r"[\W_]+", " ", value.casefold()).split()
    return " ".join(words[1:] if len(words) > 1 and words[0] == "my" else words)


def slug(name: str) -> str:
    plain = unicodedata.normalize("NFKD", name).encode("ascii", "ignore").decode()
    return re.sub(r"[^a-z0-9]+", "-", plain.lower()).strip("-")[:64].strip("-")


def plain(value: float) -> str:
    return f"{round(value, 2):g}"


def per_100g(raw, field: str) -> dict:
    if not isinstance(raw, dict):
        raise FoodError(f"{field} must be an object of nutrients")
    unknown = set(raw) - set(NUTRIENTS)
    if unknown:
        raise FoodError(f"{field} has unknown fields: {', '.join(sorted(unknown))}")
    values = {}
    for nutrient in NUTRIENTS:
        if raw.get(nutrient) is not None:
            values[nutrient] = round(float(number(raw[nutrient], f"{field}.{nutrient}", 0, PER_100G_LIMITS.get(nutrient, 100))), 2)
        elif nutrient in REQUIRED:
            raise FoodError(f"{field}.{nutrient} is required")
    if values["proteinG"] + values["carbsG"] + values["fatG"] + values.get("alcoholG", 0) > 105:
        raise FoodError(f"{field}: protein, carbohydrate, fat and alcohol come to more than 100 g in 100 g; "
                        "numbers for a serving go in label with its grams")
    return values


def from_label(raw) -> tuple[dict, dict]:
    """A label's panel as printed, and the same numbers per 100 g."""
    if not isinstance(raw, dict):
        raise FoodError("label must be an object: grams, then the panel's numbers for that many grams")
    unknown = set(raw) - {"grams", *NUTRIENTS}
    if unknown:
        raise FoodError(f"label has unknown fields: {', '.join(sorted(unknown))}")
    if raw.get("grams") is None:
        raise FoodError("label.grams is required: the weight the panel's numbers are for")
    grams = round(float(number(raw["grams"], "label.grams", 0.1, 5_000)), 2)
    panel = {"grams": grams}
    for nutrient in NUTRIENTS:
        if raw.get(nutrient) is not None:
            panel[nutrient] = round(float(number(raw[nutrient], f"label.{nutrient}", 0, health.NUTRIENT_LIMITS.get(nutrient, 2_000))), 2)
        elif nutrient in REQUIRED:
            raise FoodError(f"label.{nutrient} is required")
    return panel, per_100g({n: v * 100 / grams for n, v in panel.items() if n != "grams"}, "label")


def category(value) -> str | None:
    cleaned = text(value, "category", 40)
    if cleaned and not SLUG.match(cleaned):
        raise FoodError("category is lowercase letters, digits and hyphens, such as vegetable or supplement")
    return cleaned


def aliases(raw) -> list[str]:
    if raw is None:
        return []
    if not isinstance(raw, list) or len(raw) > 12:
        raise FoodError("aliases must be a list of at most 12 names")
    return [text(value, f"aliases[{index}]", 80, required=True) for index, value in enumerate(raw, 1)]


def servings(raw) -> dict:
    if raw is None:
        return {}
    if not isinstance(raw, dict) or len(raw) > 12:
        raise FoodError("servings must be an object of at most 12 names, each with its grams, such as {\"can\": 125}")
    named = {}
    for name, grams in raw.items():
        cleaned = (text(name, "a serving name", 40, required=True) or "").lower()
        if cleaned in named:
            raise FoodError(f"servings names {cleaned} twice")
        named[cleaned] = round(float(number(grams, f"servings.{cleaned}", 0.01, 5_000)), 2)
    return named


def captures(raw) -> list[str]:
    if raw is None:
        return []
    if not isinstance(raw, list) or len(raw) > 12:
        raise FoodError("captures must be a list of at most 12 capture ids: the photos of the food and its label")
    return [text(value, f"captures[{index}]", 64, required=True) for index, value in enumerate(raw, 1)]


def whole(event: dict) -> bool:
    """Whether a line holds everything a food is read for; one that does not is passed over as unreadable."""
    shape = {"name": str, "aliases": list, "servings": dict, "captures": list}
    shape.update({"components": list} if event.get("kind") == "recipe" else {"per100g": dict, "basis": str})
    if event.get("kind") not in KINDS or not all(isinstance(event.get(field), kind) for field, kind in shape.items()):
        return False
    if event["kind"] == "recipe":
        return all(isinstance(part, dict) and isinstance(part.get("food"), str) and isinstance(part.get("grams"), (int, float))
                   for part in event["components"]) and bool(event["components"])
    return all(isinstance(event["per100g"].get(nutrient), (int, float)) for nutrient in REQUIRED)


def read_events(root: Path) -> tuple[list[dict], int]:
    """Every definition on file, and how many lines could not be read; a torn line is passed over."""
    path = log_path(root)
    events, unreadable = [], 0
    if not path.is_file():
        return events, unreadable
    with path.open(encoding="utf-8", errors="replace") as handle:
        for line in handle:
            if not line.strip():
                continue
            try:
                event = json.loads(line)
                if not isinstance(event, dict) or not isinstance(event.get("id"), str) or event.get("event") not in EVENTS:
                    raise ValueError("not an event")
                if isinstance(event.get("version"), bool) or not isinstance(event.get("version"), int):
                    raise ValueError("no version")
                if event["event"] != "retired" and not whole(event):
                    raise ValueError("not a food")
            except ValueError:
                unreadable += 1
                continue
            events.append(event)
    return events, unreadable


class Foods:
    """The catalog as it stands: the latest version of each food that has not been retired."""

    def __init__(self, root: Path):
        self.root = root
        events, self.unreadable = read_events(root)
        self.foods: dict[str, dict] = {}
        self.versions: dict[str, int] = {}
        for event in events:
            self.versions[event["id"]] = max(self.versions.get(event["id"], 0), event["version"])
            if event["event"] == "retired":
                self.foods.pop(event["id"], None)
            else:
                self.foods[event["id"]] = event
        self._index()

    def _index(self) -> None:
        self.names = {name: food["id"] for food in self.foods.values() for name in self._keys(food)}

    @staticmethod
    def _keys(food: dict) -> set[str]:
        return {k for k in (key(value) for value in (food["id"], food["name"], *food["aliases"])) if k}

    def find(self, words) -> list[dict]:
        """Foods whose id, name, brand, category or aliases hold every word."""
        wanted = key(" ".join(words)).split()
        if not wanted:
            return []
        found = []
        for food in self.foods.values():
            hay = " ".join(key(str(value)) for value in (food["id"], food["name"], food.get("brand") or "",
                                                         food.get("category") or "", *food["aliases"]))
            if all(word in hay for word in wanted):
                found.append(food)
        return sorted(found, key=lambda food: food["id"])

    def lookup(self, name: str) -> dict:
        """The one food a name means. A name that is not an id, a name or an alias is refused, never guessed."""
        food_id = self.names.get(key(name))
        if food_id:
            return self.foods[food_id]
        close = self.find(name.split())[:5] if key(name) else []
        hint = "; close: " + ", ".join(f"{food['id']} ({food['name']})" for food in close) if close else ""
        raise FoodError(f"no food named {name!r} in the catalog{hint}")

    def yield_g(self, food: dict) -> float:
        return food["yieldG"] or round(sum(part["grams"] for part in food["components"]), 2)

    def servings(self, food: dict) -> dict:
        """A food's named servings; a recipe with none has one, the batch it makes."""
        return food["servings"] or ({"batch": self.yield_g(food)} if food["kind"] == "recipe" else {})

    def grams_for(self, food: dict, spec: dict, field: str) -> tuple[float, str]:
        """The weight an amount means, and the amount as a person would read it."""
        by_weight, by_serving = spec.get("grams") is not None, spec.get("servings") is not None
        if by_weight == by_serving:
            raise FoodError(f"{field} needs grams or servings, one of them")
        if by_weight:
            if spec.get("serving") is not None:
                raise FoodError(f"{field}.serving goes with servings, not grams")
            grams = float(number(spec["grams"], f"{field}.grams", 0.01, 100_000))
            return grams, f"{plain(grams)} g"
        count = float(number(spec["servings"], f"{field}.servings", 0.01, 1_000))
        options = self.servings(food)
        name = spec.get("serving")
        if name is None:
            if len(options) != 1:
                known = f"name one with serving: {', '.join(options)}" if options else "give grams"
                raise FoodError(f"{field}: {food['id']} has {len(options) or 'no'} servings; {known}")
            name = next(iter(options))
        elif not isinstance(name, str) or name.lower().strip() not in options:
            known = f"it has {', '.join(options)}" if options else "it has none; give grams"
            raise FoodError(f"{field}: {food['id']} has no serving named {name!r}; {known}")
        name = name.lower().strip()
        grams = float(number(count * options[name], f"{field}: {plain(count)} {name} of {food['id']} in grams", 0.01, 100_000))
        return grams, f"{plain(count)} {name} ({plain(grams)} g)"

    def nutrients(self, food: dict, grams: float, trail: tuple[str, ...] = ()) -> tuple[dict, dict]:
        """What that weight of a food holds, unrounded, and the weight of each ingredient in it."""
        if food["kind"] == "ingredient":
            return {n: v * grams / 100 for n, v in food["per100g"].items()}, {food["id"]: grams}
        if food["id"] in trail:
            raise FoodError(f"{food['id']} would contain itself: {' > '.join((*trail, food['id']))}")
        if len(trail) >= MAX_DEPTH:
            raise FoodError(f"recipes nest more than {MAX_DEPTH} deep at {food['id']}")
        scale = grams / self.yield_g(food)
        sums: dict[str, float] = {}
        parts: dict[str, float] = {}
        for component in food["components"]:
            child = self.foods.get(component["food"])
            if not child:
                raise FoodError(f"{food['id']} uses {component['food']}, which is not in the catalog")
            values, leaves = self.nutrients(child, component["grams"] * scale, (*trail, food["id"]))
            for nutrient, value in values.items():
                sums[nutrient] = sums.get(nutrient, 0) + value
            for leaf, weight in leaves.items():
                parts[leaf] = parts.get(leaf, 0) + weight
        return {n: sums[n] for n in NUTRIENTS if n in sums}, parts

    def per_100g(self, food: dict) -> dict:
        return {n: round(v, 2) for n, v in self.nutrients(food, 100)[0].items()}

    def amount(self, name: str, spec: dict, field: str = "amount") -> dict:
        """An amount of a food as the meal log stores it: its numbers, and which food and version they came from."""
        food = self.lookup(name)
        grams, label = self.grams_for(food, spec, field)
        values, parts = self.nutrients(food, grams)
        item = {"name": food["name"], "amount": label}
        for nutrient, value in values.items():
            item[nutrient] = health.nutrient_amount(value, f"{field}: {label} of {food['id']}: {nutrient}", nutrient)
        item["food"] = {"id": food["id"], "version": food["version"], "grams": round(grams, 2)}
        if food["kind"] == "recipe":
            item["parts"] = [{"id": leaf, "version": self.foods[leaf]["version"], "grams": round(weight, 2)}
                             for leaf, weight in parts.items()]
        return item

    def used_in(self, food_id: str) -> list[str]:
        return sorted(f["id"] for f in self.foods.values() if f["kind"] == "recipe" and any(c["food"] == food_id for c in f["components"]))

    def view(self, food: dict) -> dict:
        """A food as the commands print it; a recipe's numbers per 100 g are worked out here, never stored."""
        shown = {"id": food["id"], "version": food["version"], "kind": food["kind"], "name": food["name"],
                 "brand": food.get("brand"), "category": food.get("category"), "aliases": food["aliases"]}
        try:
            shown["per100g"] = self.per_100g(food)
        except FoodError as error:
            # Only a damaged log gets here: a write is refused before it can leave a recipe like this.
            shown["per100g"], shown["problem"] = None, str(error)
        shown["servings"] = self.servings(food)
        if food["kind"] == "recipe":
            shown["yieldG"] = self.yield_g(food)
            shown["components"] = [{"food": c["food"], "name": self.foods.get(c["food"], {}).get("name"), "grams": c["grams"]} for c in food["components"]]
        else:
            shown["basis"] = food["basis"]
            if food["label"]:
                shown["label"] = food["label"]
        return {**shown, "captures": food["captures"], "note": food.get("note"), "recordedAt": food.get("recordedAt")}


class Catalog(Foods):
    """The catalog's one writer at a time, so two turns never define one name twice."""

    def __init__(self, root: Path, now: datetime | None = None):
        self._root = root
        self.now = (now or datetime.now(timezone.utc)).astimezone(timezone.utc)

    def __enter__(self):
        directory = log_path(self._root).parent
        directory.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.lock = open(directory / ".lock", "w")
        fcntl.flock(self.lock, fcntl.LOCK_EX)
        super().__init__(self._root)
        return self

    def __exit__(self, *_):
        self.lock.close()

    def _components(self, raw) -> list[dict]:
        if not isinstance(raw, list) or not raw or len(raw) > 40:
            raise FoodError("components must be a list of 1 to 40 catalog foods, each with grams or servings")
        weights: dict[str, float] = {}
        for index, entry in enumerate(raw, 1):
            field = f"components[{index}]"
            if not isinstance(entry, dict):
                raise FoodError(f"{field} must be an object")
            unknown = set(entry) - {"food", "grams", "servings", "serving"}
            if unknown:
                raise FoodError(f"{field} has unknown fields: {', '.join(sorted(unknown))}")
            food = self.lookup(text(entry.get("food"), f"{field}.food", 120, required=True))
            weights[food["id"]] = weights.get(food["id"], 0) + self.grams_for(food, entry, field)[0]
        return [{"food": food_id, "grams": round(grams, 2)} for food_id, grams in weights.items()]

    def _body(self, raw, before: dict | None = None) -> dict:
        """A definition as stored, without its id, version or the time recorded."""
        if not isinstance(raw, dict):
            raise FoodError("the food must be a JSON object")
        unknown = set(raw) - {"id", *DEFINABLE}
        if unknown:
            raise FoodError(f"unknown fields: {', '.join(sorted(unknown))}")
        if before:
            # A revision names what changes; the rest carries over. null clears a field.
            carried = {k: before[k] for k in DEFINABLE if before.get(k) not in (None, [], {})}
            if "label" in carried or "label" in raw:
                carried.pop("per100g", None)  # worked out from the label again
            if raw.get("per100g") is not None and carried.pop("label", None):
                carried.pop("basis", None)  # numbers no longer read off that label: say how they are known
            raw = {**carried, **{k: v for k, v in raw.items() if k != "id"}}
        recipe = raw.get("components") is not None
        if before and (before["kind"] == "recipe") != recipe:
            raise FoodError("a food keeps its kind; retire it and define a new one")
        body = {"kind": "recipe" if recipe else "ingredient", "name": text(raw.get("name"), "name", 120, required=True),
                "brand": text(raw.get("brand"), "brand", 80), "category": category(raw.get("category")),
                "aliases": aliases(raw.get("aliases")), "servings": servings(raw.get("servings")),
                "captures": captures(raw.get("captures")), "note": text(raw.get("note"), "note", 600)}
        if recipe:
            for field in ("basis", "per100g", "label"):
                if raw.get(field) is not None:
                    raise FoodError(f"a recipe's numbers come from its components; drop {field}")
            body["components"] = self._components(raw["components"])
            body["yieldG"] = None if raw.get("yieldG") is None else round(float(number(raw["yieldG"], "yieldG", 0.1, 1_000_000)), 2)
            return body
        if raw.get("yieldG") is not None:
            raise FoodError("yieldG belongs to a recipe")
        if raw.get("basis") not in BASIS:
            raise FoodError(f"basis must be one of {', '.join(BASIS)}: how the numbers are known")
        if (raw.get("per100g") is None) == (raw.get("label") is None):
            raise FoodError("an ingredient needs per100g or label, one of them")
        body["basis"] = raw["basis"]
        if raw.get("label") is not None:
            body["label"], body["per100g"] = from_label(raw["label"])
        else:
            body["label"], body["per100g"] = None, per_100g(raw["per100g"], "per100g")
        return body

    def _write(self, event: str, food_id: str, body: dict) -> dict:
        version = self.versions.get(food_id, 0) + (0 if event == "retired" else 1)
        record = {"schemaVersion": SCHEMA_VERSION, "event": event, "id": food_id, "version": version,
                  "recordedAt": self.now.isoformat(timespec="seconds"), **body}
        standing = {k: v for k, v in self.foods.items() if k != food_id}
        if event != "retired":
            taken = {name: other["id"] for other in standing.values() for name in self._keys(other)}
            clash = sorted({f"{name!r} is {taken[name]}" for name in self._keys(record) if name in taken})
            if clash:
                raise FoodError(f"a name must mean one food: {'; '.join(clash)}")
            standing[food_id] = record
            # Before anything is written: the change may not leave any food unable to be weighed out. A recipe
            # that was already broken (a damaged log) does not block an unrelated change, or its own repair.
            already = self._problems(self.foods)
            caused = {name: problem for name, problem in self._problems(standing).items() if name == food_id or name not in already}
            if caused:
                raise FoodError(next(iter(caused.values())))
        health.append_line(log_path(self.root), record)
        self.foods, self.versions[food_id] = standing, version
        self._index()
        return record

    def _problems(self, foods: dict[str, dict]) -> dict[str, str]:
        """Why each food that cannot be weighed out cannot: a component is missing, a recipe contains itself
        or nests too deep, or 100 g of it would hold more than 100 g can."""
        previous, self.foods = self.foods, foods
        problems = {}
        try:
            for food in foods.values():
                try:
                    per_100g(self.nutrients(food, 100)[0], f"{food['id']} per 100 g")
                except FoodError as error:
                    problems[food["id"]] = str(error)
        finally:
            self.foods = previous
        return problems

    def define(self, raw) -> dict:
        body = self._body(raw)
        food_id = raw.get("id") if raw.get("id") is not None else slug(body["name"])
        if not isinstance(food_id, str) or not SLUG.match(food_id) or len(food_id) > 64:
            raise FoodError("id is lowercase letters and digits joined by hyphens; give one when the name has none")
        if food_id in self.foods:
            raise FoodError(f"{food_id} is already in the catalog; use revise {food_id}")
        return self._write("defined", food_id, body)

    def revise(self, name: str, raw) -> tuple[dict, bool]:
        before = self.lookup(name)
        if isinstance(raw, dict) and raw.get("id") not in (None, before["id"]):
            raise FoodError("a food keeps its id; retire it and define a new one")
        body = self._body(raw, before)
        if all(before.get(field) == value for field, value in body.items()):
            return before, False
        return self._write("revised", before["id"], body), True

    def retire(self, name: str) -> dict:
        food = self.lookup(name)
        users = self.used_in(food["id"])
        if users:
            raise FoodError(f"{food['id']} is used in {', '.join(users)}; revise or retire those first")
        self._write("retired", food["id"], {})
        return food


# The readable view: one Markdown page of the whole catalog, built from the definitions, never an authority.

COLUMNS = (("kcal", "kcal"), ("proteinG", "Protein"), ("carbsG", "Carbs"), ("fatG", "Fat"), ("fiberG", "Fiber"),
           ("sugarG", "Sugar"), ("sodiumMg", "Sodium mg"), ("caffeineMg", "Caffeine mg"))


def cell(value) -> str:
    return str(value if value is not None else "").replace("|", "/").replace("\n", " ")


def table(header: list[str], rows: list[list]) -> list[str]:
    return ["| " + " | ".join(header) + " |", "|" + " --- |" * len(header),
            *("| " + " | ".join(cell(value) for value in row) + " |" for row in rows), ""]


def render(catalog: Foods) -> str:
    """The catalog as a page a person can read: ingredients by category, then each recipe with its ratio."""
    shown = [catalog.view(food) for food in sorted(catalog.foods.values(), key=lambda food: key(food["name"]))]
    ingredients = [food for food in shown if food["kind"] == "ingredient"]
    recipes = [food for food in shown if food["kind"] == "recipe"]
    numbers = lambda food: [plain(food["per100g"][n]) if n in (food["per100g"] or {}) else "" for n, _ in COLUMNS]  # noqa: E731
    sizes = lambda food: ", ".join(f"{name} {plain(grams)} g" for name, grams in food["servings"].items())  # noqa: E731
    lines = ["# Food catalog", "",
             f"Ingredients: {len(ingredients)}. Recipes: {len(recipes)}. Every number is per 100 g. This page is rebuilt from the "
             "definitions in `evidence/health/foods` whenever one changes; change a food with `foods.py`, not here.", ""]
    if ingredients:
        lines += ["## Ingredients", ""]
    for group in sorted({food["category"] or "" for food in ingredients}, key=lambda name: (not name, name)):
        rows = [[food["name"], food["brand"], *numbers(food), sizes(food), food["basis"], f"`{food['id']}` v{food['version']}"]
                for food in ingredients if (food["category"] or "") == group]
        lines += [f"### {group or 'uncategorized'}", "",
                  *table(["Food", "Brand", *(title for _, title in COLUMNS), "Servings", "Numbers from", "Id"], rows)]
    if recipes:
        lines += ["## Recipes", ""]
    for food in recipes:
        about = [f"`{food['id']}` v{food['version']}", f"makes {plain(food['yieldG'])} g", food["category"], sizes(food)]
        lines += [f"### {cell(food['name'])}", "", " · ".join(part for part in about if part), ""]
        for remark in (food["note"], food.get("problem") and f"Cannot be weighed out: {food['problem']}"):
            if remark:
                lines += [cell(remark), ""]
        lines += table(["Per 100 g", *(title for _, title in COLUMNS)], [["", *numbers(food)]])
        weight = sum(part["grams"] for part in food["components"])
        lines += table(["Component", "g", "Share"], [[part["name"] or part["food"], plain(part["grams"]), f"{part['grams'] * 100 / weight:.1f}%"]
                                                     for part in food["components"]])
    return "\n".join(lines).rstrip() + "\n"


def write_view(catalog: Foods) -> str:
    path = view_path(catalog.root)
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    temp = path.with_name(path.name + ".tmp")
    with os.fdopen(os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w", encoding="utf-8") as handle:
        handle.write(render(catalog))
    os.replace(temp, path)
    return str(path)


def main(argv: list[str] | None = None, stdin=sys.stdin, stdout=sys.stdout, now: datetime | None = None) -> int:
    parser = argparse.ArgumentParser(description="The owner's food catalog: ingredients and recipes per 100 g.")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("define", help="add a food read as JSON from standard input")
    commands.add_parser("revise", help="change the named fields of a food, read as JSON from standard input").add_argument("food")
    commands.add_parser("retire", help="take a food out of the catalog").add_argument("food")
    commands.add_parser("show", help="one food, by id, name or alias").add_argument("food")
    listing = commands.add_parser("list", help="the catalog, with numbers per 100 g")
    listing.add_argument("--kind", choices=KINDS)
    listing.add_argument("--category")
    listing.add_argument("--brand")
    commands.add_parser("find", help="foods whose name, brand, category or aliases hold every word").add_argument("words", nargs="+")
    weigh = commands.add_parser("amount", help="what an amount of a food holds")
    weigh.add_argument("food")
    weigh.add_argument("--grams", type=float)
    weigh.add_argument("--servings", type=float)
    weigh.add_argument("--serving")
    commands.add_parser("render", help="rebuild the readable page of the catalog")
    args = parser.parse_args(argv)
    try:
        root = health.data_root()
        if args.command in ("define", "revise", "retire"):
            try:
                raw = json.load(stdin) if args.command != "retire" else None
            except (ValueError, RecursionError) as error:
                raise FoodError(f"standard input is not JSON: {error}") from error
            with Catalog(root, now) as catalog:
                if args.command == "define":
                    record, status = catalog.define(raw), "defined"
                elif args.command == "revise":
                    record, changed = catalog.revise(args.food, raw)
                    status = "revised" if changed else "unchanged"
                else:
                    record, status = catalog.retire(args.food), "retired"
                result = {"status": status, "food": catalog.view(record) if status != "retired" else {"id": record["id"], "name": record["name"]}}
                unreadable = catalog.unreadable
                try:
                    result["page"] = write_view(catalog)
                except (OSError, FoodError) as error:
                    # The definition is on file; only its readable page is behind. `render` builds it again.
                    result["pageError"] = str(error)
        else:
            catalog = Foods(root)
            unreadable = catalog.unreadable
            if args.command == "show":
                food = catalog.lookup(args.food)
                result = {"food": catalog.view(food), "usedIn": catalog.used_in(food["id"])}
            elif args.command == "render":
                result = {"page": write_view(catalog), "count": len(catalog.foods)}
            elif args.command == "amount":
                result = catalog.amount(args.food, {"grams": args.grams, "servings": args.servings, "serving": args.serving})
            else:
                rows = catalog.find(args.words) if args.command == "find" else sorted(catalog.foods.values(), key=lambda food: food["id"])
                if args.command == "list":
                    rows = [f for f in rows if (not args.kind or f["kind"] == args.kind)
                            and (not args.category or f["category"] == args.category)
                            and (not args.brand or key(f["brand"] or "") == key(args.brand))]
                result = {"foods": [catalog.view(food) for food in rows], "count": len(rows)}
        if unreadable:
            # Said every time, so a damaged catalog is never mistaken for a short one.
            result["unreadableLines"] = unreadable
    except FoodError as error:
        print(f"foods: {error}", file=sys.stderr)
        return 2
    except OSError as error:
        print(f"foods: the catalog could not be read or written: {error}", file=sys.stderr)
        return 1
    json.dump(result, stdout, ensure_ascii=False, indent=2)
    stdout.write("\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
