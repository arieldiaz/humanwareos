# Meal log

What the owner ate and drank, estimated by an agent from a capture. `meals.py` is the food front end of the [health event log](../health/README.md): a meal is a `food` event there, so meals, sleep, weight and the rest share one log and one writer. It validates a meal and does the arithmetic; the agent supplies the foods and their numbers. Standard library only.

## When a capture is marked `meal`

Capture intake names this file in the turn it admits for a capture whose context is `meal` (a photo, usually with a typed or dictated note; sometimes a note or recording alone). The turn does this, in order:

1. **Read the capture.** Open the photo at the request record's `evidencePath` and read `transcript`, the owner's note. The note outranks the photo: "half of this", "oat milk", "second helping" change the estimate.
2. **Name each food and drink and its amount.** One item per thing on the plate or in the glass, with an amount a person would recognize ("1 cup cooked", "2 slices", "12 oz"). Use what the photo shows for scale: the plate, a hand, cutlery, packaging, a label. Read a visible nutrition label or menu rather than estimating. Count cooking fat, dressing and sauces that are evidently there.
3. **Estimate each item:** `kcal`, `proteinG`, `carbsG`, `fatG` always; `fiberG`, `sugarG`, `saturatedFatG`, `sodiumMg`, `alcoholG`, `caffeineMg`, `waterMl` when they are material to that item. Leave out what you cannot estimate; do not write zero for unknown.
4. **Log it** with `add`. `eatenAt` is the request record's `capturedAt` (the app sends when the photo was taken) unless the note says another time. `confidence` is `high` for a label or a standard packaged item, `medium` for a clearly visible plate, `low` when portions or contents are a guess. `assumptions` is the one or two guesses that would move the number most.
5. **Reply in the thread**, short: the title, calories, protein, carbohydrate and fat for the entry, anything notable (alcohol, caffeine, very high sodium), the confidence with its main assumption, and the day's running total from the tool's output. No advice and no judgment of the food unless the owner asks.

Do not ask before logging. A wrong guess is cheap to fix and a question delays every meal; state the assumption instead. Ask only when the photo shows no food or drink at all.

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

`kind` is `meal`, `snack` or `drink`. Totals are never supplied: the tool sums the items, and an entry carrying its own totals is refused. `add`, `revise` and `remove` print the stored entry and that day's totals and count; `day` prints the day's entries and totals; `range` prints one total per day, including empty days, for at most a year. A refusal exits 2 with one line on standard error and writes nothing. `eatenAt` may not be in the future or more than a year back.

A capture is logged once: a second `add` with the same `captureId` is refused and names the existing entry, so a turn that runs twice cannot double a meal. `revise` restates the whole entry under the same id; the capture, thread and note carry over unless restated, and it cannot take a capture another entry holds.

## Storage

A meal is a `food` event in `$HUMANWARE_DATA_ROOT/evidence/health/events/<yyyy-mm>.jsonl`, mode 0600, one event per line, filed by the month it was recorded; [the health log README](../health/README.md) has the line format. The meal's `eatenAt` is the event's `occurredAt`, `kind` its `type`, `captureId` its `externalId` under source `meals`, and the title, items, confidence, assumptions, thread and model are its `payload`. Entry totals are never stored: they are summed from the items on every read, and `day` and `range` sum those. Nothing is edited or deleted; the entry that stands is the last line for its id, and a removed id is gone from every view. A line that cannot be read, such as one cut short by a crash, is passed over and never joined to the next write; every command then reports `unreadableLines`, which is worth telling the owner, because an entry may be missing. The numbers are estimates from a photo, not measurements, and each entry says how sure and on what assumption.

Meals logged before the health log existed are in `evidence/meals/events/`. That directory is evidence and is never edited; `health.py migrate-meals` replays it into the health log once, and nothing reads it afterwards.

## Tests

```sh
python3 -m unittest discover -s ops/meals
```

Made-up meals in a temporary data root; the health log's tests cover the move from the old directory. They do not prove any estimate is accurate, or the capture intake path that starts the turn.
