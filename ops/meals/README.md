# Meal log

What the owner ate and drank, estimated by an agent from a capture. `meals.py` is the food front end of the [health event log](../health/README.md): a meal is a `food` event there, so meals, sleep, weight and the rest share one log and one writer. It validates a meal and does the arithmetic; the agent supplies the foods and their numbers. `foods.py` is the [food catalog](#the-food-catalog): the owner's own ingredients and recipes per 100 g, which a meal names by weight instead of estimating. Standard library only.

## When a capture is marked `meal`

Capture intake names this file in the turn it admits for a capture whose context is `meal` (a photo, usually with a typed or dictated note; sometimes a note or recording alone). The turn does this, in order:

1. **Read the capture.** Open the photo at the request record's `evidencePath` and read `transcript`, the owner's note. The note outranks the photo: "half of this", "oat milk", "second helping" change the estimate.
2. **Name each food and drink and its amount.** One item per thing on the plate or in the glass, with an amount a person would recognize ("1 cup cooked", "2 slices", "12 oz"). Use what the photo shows for scale: the plate, a hand, cutlery, packaging, a label. Read a visible nutrition label or menu rather than estimating. Count cooking fat, dressing and sauces that are evidently there.
3. **Look each one up in the catalog first:** `foods.py find <words>`. Anything the owner calls theirs ("my sardines", "morning shake", "200 g of my ground beef") and any packaged product may be there. A food that is goes in as `{"food": "<id, name or alias>", "grams": 200}` or `{"food": …, "servings": 1, "serving": "can"}` and the tool works out its numbers; send no numbers of your own for it. When a named food is not there, estimate it and say in the reply that it is not in the catalog yet.
4. **Estimate the rest:** `kcal`, `proteinG`, `carbsG`, `fatG` always; `fiberG`, `sugarG`, `saturatedFatG`, `sodiumMg`, `alcoholG`, `caffeineMg`, `waterMl` when they are material to that item. Leave out what you cannot estimate; do not write zero for unknown.
5. **Log it** with `add`. `eatenAt` is the request record's `capturedAt` (the app sends when the photo was taken) unless the note says another time. `confidence` is `high` for a label or a standard packaged item, `medium` for a clearly visible plate, `low` when portions or contents are a guess. `assumptions` is the one or two guesses that would move the number most.
6. **Reply in the thread**, short: the title, calories, protein, carbohydrate and fat for the entry, anything notable (alcohol, caffeine, very high sodium), the confidence with its main assumption, and the day's running total from the tool's output. No advice and no judgment of the food unless the owner asks.

Do not ask before logging. A wrong guess is cheap to fix and a question delays every meal; state the assumption instead. Ask only when the photo shows no food or drink at all.

**A capture that adds to the catalog.** When the note says a food is for the catalog, or names it as the owner's own with its label in the photo ("these are my sardines"), `define` it from the label with the capture's id under `captures`, and say what was added and its numbers per 100 g. Log a meal as well only if the note says it was eaten. When a label in a meal photo disagrees with the catalog's numbers for that food, `revise` the food from the label and say so.

When the owner answers in the thread with a correction ("that was two", "no cheese"), `revise` the entry with the full corrected item list and reply with the new numbers. When they say it was not theirs or should not count, `remove` it.

## Commands

The time zone decides which day a meal belongs to; pass the instance's with `--tz`, or set `HUMANWARE_TIME_ZONE`. `HUMANWARE_DATA_ROOT` names the data root.

```sh
python3 ops/meals/meals.py --tz <zone> add < entry.json
python3 ops/meals/meals.py --tz <zone> revise <id> < entry.json
python3 ops/meals/meals.py --tz <zone> remove <id>
python3 ops/meals/meals.py --tz <zone> day [YYYY-MM-DD | today | yesterday]
python3 ops/meals/meals.py --tz <zone> range <first day> <last day>
```

An entry on standard input:

```json
{
  "eatenAt": "2026-03-04T16:05:00Z",
  "kind": "meal",
  "title": "Eggs and toast",
  "items": [
    {"name": "Scrambled eggs", "amount": "2 large", "kcal": 180, "proteinG": 12.6, "carbsG": 1.2, "fatG": 13.4, "sodiumMg": 190},
    {"name": "Sourdough toast", "amount": "1 slice", "kcal": 120, "proteinG": 4, "carbsG": 23, "fatG": 1, "fiberG": 1.1}
  ],
  "confidence": "medium",
  "assumptions": "Eggs cooked in about a teaspoon of butter, counted in the eggs.",
  "note": "the owner's note, as sent",
  "captureId": "the request record's captureId",
  "thread": "link to the Slack thread",
  "model": "the model that made the estimate"
}
```

An item is either an estimate, with `name`, `amount` and its numbers as above, or a catalog food by weight, which the tool turns into the same shape and marks with where its numbers came from:

```json
{"name": "House pickles", "amount": "150 g", "kcal": 28.8, "proteinG": 1.1, "carbsG": 6.8, "fatG": 0.1, "sodiumMg": 1162.7,
 "food": {"id": "house-pickles", "version": 1, "grams": 150.0},
 "parts": [{"id": "cucumber", "version": 1, "grams": 120.0}, {"id": "onion", "version": 1, "grams": 27.0},
           {"id": "salt", "version": 1, "grams": 3.0}]}
```

`food` is the catalog food, the version of its definition that was used, and the weight eaten. `parts`, on a recipe, is the weight of each ingredient in that amount, so a vegetable eaten inside a pickle is still counted by weight. A logged meal keeps these numbers when the catalog later changes. `revise` restates items: one of the entry's own items sent back exactly as stored keeps its numbers, and one named again (`"food": "<name>"`) is worked out from the catalog as it stands. A `food` or `parts` object is refused anywhere else, so a catalog reference is always the tool's arithmetic. When the catalog has lines it could not read, `add` and `revise` of a catalog item report `catalogUnreadableLines`: a lost revision may mean an older version's numbers, which is worth telling the owner.

`kind` is `meal`, `snack` or `drink`. Totals are never supplied: the tool sums the items, and an entry carrying its own totals is refused. `add`, `revise` and `remove` print the stored entry and that day's totals and count; `day` prints the day's entries and totals; `range` prints one total per day, including empty days, for at most a year. A refusal exits 2 with one line on standard error and writes nothing. `eatenAt` may not be in the future or more than a year back.

A capture is logged once: a second `add` with the same `captureId` is refused and names the existing entry, so a turn that runs twice cannot double a meal. `revise` restates the whole entry under the same id; the capture, thread and note carry over unless restated, and it cannot take a capture another entry holds.

## The food catalog

The owner's library of foods: ingredients they buy and like, and recipes they make. Every number is per 100 g, so any amount is arithmetic. The agent supplies a definition; the tool validates it, converts a label to 100 g, and works out every amount.

```sh
python3 ops/meals/foods.py define < food.json
python3 ops/meals/foods.py revise <food> < fields.json
python3 ops/meals/foods.py retire <food>
python3 ops/meals/foods.py show <food>
python3 ops/meals/foods.py list [--kind ingredient|recipe] [--category C] [--brand B]
python3 ops/meals/foods.py find <words…>
python3 ops/meals/foods.py amount <food> (--grams N | --servings N [--serving NAME])
python3 ops/meals/foods.py render
```

`<food>` is an id, a name or an alias. Case, punctuation and a leading "my" do not matter, so "My Sardines" finds the alias `sardines`. A name that matches nothing is refused with the close ones listed; the tool never guesses, and one name can mean only one food. `find` is the loose one: it lists every food whose id, name, brand, category or aliases contain each word.

An ingredient, from its label:

```json
{
  "name": "Sardines in olive oil",
  "brand": "Northfield",
  "category": "fish",
  "aliases": ["my sardines"],
  "basis": "label",
  "label": {"grams": 85, "kcal": 170, "proteinG": 18, "carbsG": 0, "fatG": 11, "sodiumMg": 250},
  "servings": {"can": 85},
  "captures": ["the capture id of the label photo"],
  "note": "the one in oil, not in water"
}
```

`label` is the panel as printed, for the grams it names; the tool keeps it and stores the same numbers per 100 g. A food with no label takes `per100g` directly instead, and a revision that replaces a label with `per100g` restates `basis`. `basis` says how the numbers are known: `label`, `reference` (a nutrient table; name it in `note`) or `estimate`. `brand` is for a food whose numbers depend on who makes it; leave it out for one that is the same from anyone, such as creatine or a raw vegetable. `category` is a lowercase word the owner would browse by (`vegetable`, `fish`, `supplement`). `servings` names the units the owner speaks in, each with its grams. Numbers that cannot hold in 100 g are refused, which catches a serving's numbers sent as `per100g`.

A recipe is a ratio of catalog foods and gets its numbers from them:

```json
{
  "name": "House pickles",
  "aliases": ["my pickles"],
  "category": "vegetable",
  "components": [{"food": "cucumber", "grams": 800}, {"food": "onion", "grams": 180}, {"food": "salt", "grams": 20}],
  "yieldG": 1000,
  "servings": {"jar": 500}
}
```

A component is a food with `grams`, or with `servings` and a `serving` name, which is turned into grams when the recipe is defined and does not follow a later change to that serving. `yieldG` is what the finished recipe weighs when that differs from what went in (cooked down, drained); left out, it is the sum. A recipe sums each nutrient over the components that carry it, as a day's total does, so a nutrient only some components list is a floor. A recipe with no `servings` has one, `batch`, its whole yield, so a shake mixed once is `"servings": 1`. A recipe may use another recipe, never itself. Brine or oil the owner does not eat belongs out of `components`, or the recipe counts it.

`define`, `revise` and `retire` print the food as it stands; `revise` names only the fields that change, `null` clears one, and a food keeps its id and its kind. `show` adds the recipes a food is `usedIn`; a food in use cannot be retired. `amount` prints what an amount holds, in the shape the meal log stores. A refusal exits 2 with one line on standard error and writes nothing; a change that would leave any recipe unable to be weighed out, or holding more than 100 g can, is one.

Definitions are append-only JSON lines in `$HUMANWARE_DATA_ROOT/evidence/health/foods/events.jsonl`, mode 0600: `defined`, `revised` and `retired`, each `defined` or `revised` line the whole food with the next `version`. The food that stands is the last line for its id. A recipe's numbers per 100 g are worked out on every read from its components as they stand, never stored. Every write also rebuilds `generated/health/foods/catalog.md`, one page of the whole catalog for a person to read: ingredients by category with brand and numbers per 100 g, then each recipe with its ratio. The page is never an authority; `render` builds it again from the definitions, and a write whose page could not be built still stands and reports `pageError`. `list` is the same catalog as JSON, for an index or another system to read. A line that cannot be read, or does not hold a whole food, is passed over and counted in `unreadableLines` on every command; a recipe left without a component that way is listed with its `problem` and no numbers until the component is defined again.

## Storage

A meal is a `food` event in `$HUMANWARE_DATA_ROOT/evidence/health/events/<yyyy-mm>.jsonl`, mode 0600, one event per line, filed by the month it was recorded; [the health log README](../health/README.md) has the line format. The meal's `eatenAt` is the event's `occurredAt`, `kind` its `type`, `captureId` its `externalId` under source `meals`, and the title, items, confidence, assumptions, thread and model are its `payload`. Entry totals are never stored: they are summed from the items on every read, and `day` and `range` sum those. Nothing is edited or deleted; the entry that stands is the last line for its id, and a removed id is gone from every view. A line that cannot be read, such as one cut short by a crash, is passed over and never joined to the next write; every command then reports `unreadableLines`, which is worth telling the owner, because an entry may be missing. The numbers are estimates from a photo, not measurements, and each entry says how sure and on what assumption.

Meals logged before the health log existed are in `evidence/meals/events/`. That directory is evidence and is never edited; `health.py migrate-meals` replays it into the health log once, and nothing reads it afterwards.

## Tests

```sh
python3 -m unittest discover -s ops/meals
```

Made-up meals and foods in a temporary data root; the health log's tests cover the move from the old directory. They do not prove any estimate or any label reading is accurate, or the capture intake path that starts the turn.
