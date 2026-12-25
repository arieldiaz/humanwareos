#!/usr/bin/env python3
"""The meal log: what the owner ate and drank, as an agent estimated it from a capture.

This is the food front end of the health event log in ../health: a meal is a `food`
event there, so there is one log and one writer. The procedure an agent follows and the
commands are in README.md beside this file. The agent supplies the items; an item's
numbers are the agent's estimate or, for a food in the catalog (foods.py), worked out
from its weight. Every total here is arithmetic, never a model's. Standard library only.
"""
from __future__ import annotations

import argparse
from datetime import date, datetime, timedelta
import json
import os
from pathlib import Path
import sys
from zoneinfo import ZoneInfo

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "health"))
import health  # noqa: E402
import foods  # noqa: E402

KINDS = ("meal", "snack", "drink")
CONFIDENCE = ("low", "medium", "high")
# Per item and summed per entry and per day. Only kcal and the three macros are required.
REQUIRED = health.REQUIRED_NUTRIENTS
NUTRIENTS = health.NUTRIENTS
MealError = health.HealthError
text = health.text


def normalize_items(raw, root: Path | None = None, stored: tuple = ()) -> list[dict]:
    """Items as stored. One that names a catalog food gets its numbers from the catalog as it stands now.

    `stored` is the items of the entry being revised: only one of those, sent back exactly,
    may carry a catalog reference, so a reference is always the tool's own arithmetic.
    """
    if not isinstance(raw, list) or not raw or len(raw) > 40:
        raise MealError("items must be a list of 1 to 40 foods or drinks")
    items, catalog = [], None
    for index, entry in enumerate(raw, 1):
        field = f"items[{index}]"
        if not isinstance(entry, dict):
            raise MealError(f"{field} must be an object")
        if isinstance(entry.get("food"), str):
            unknown = set(entry) - {"food", "grams", "servings", "serving"}
            if unknown:
                raise MealError(f"{field} names a catalog food, so its name and numbers come from the catalog; drop {', '.join(sorted(unknown))}")
            if root is None:
                raise MealError(f"{field} names a catalog food, and no catalog was given")
            catalog = catalog or foods.Foods(root)
            items.append(catalog.amount(text(entry["food"], f"{field}.food", 120, required=True), entry, field))
            continue
        if entry.get("food") is not None or entry.get("parts") is not None:
            if entry not in stored:
                raise MealError(f"{field} carries a catalog reference it was not logged with; name the food "
                                "(\"food\": \"<name>\") to weigh it out, or send an item of this entry back unchanged")
            items.append(dict(entry))
            continue
        unknown = set(entry) - {"name", "amount", *NUTRIENTS}
        if unknown:
            raise MealError(f"{field} has unknown fields: {', '.join(sorted(unknown))}")
        item = {"name": text(entry.get("name"), f"{field}.name", 120, required=True),
                "amount": text(entry.get("amount"), f"{field}.amount", 120)}
        for nutrient in NUTRIENTS:
            if nutrient in entry and entry[nutrient] is not None:
                item[nutrient] = health.nutrient_amount(entry[nutrient], f"{field}.{nutrient}", nutrient)
            elif nutrient in REQUIRED:
                raise MealError(f"{field}.{nutrient} is required")
        items.append(item)
    return items


def eaten_at(value, zone: ZoneInfo, now: datetime) -> datetime:
    if not isinstance(value, str):
        raise MealError("eatenAt is required: ISO 8601, the capture's capturedAt unless the owner said otherwise")
    try:
        when = datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
    except ValueError as error:
        raise MealError("eatenAt is not ISO 8601") from error
    when = (when.replace(tzinfo=zone) if when.tzinfo is None else when).astimezone(zone)
    if when > now + timedelta(minutes=5):
        raise MealError("eatenAt is in the future")
    if when < now - timedelta(days=366):
        raise MealError("eatenAt is more than a year ago")
    return when


def food_event(raw, zone: ZoneInfo, now: datetime, root: Path | None = None, stored: tuple = ()) -> dict:
    """The meal as a health event; the log checks it again and adds the id and the time recorded."""
    if not isinstance(raw, dict):
        raise MealError("the entry must be a JSON object")
    known = {"eatenAt", "kind", "title", "items", "confidence", "assumptions", "note", "captureId", "thread", "model"}
    unknown = set(raw) - known
    if unknown:
        raise MealError(f"unknown fields: {', '.join(sorted(unknown))}")
    kind = raw.get("kind", "meal")
    if kind not in KINDS:
        raise MealError(f"kind must be one of {', '.join(KINDS)}")
    confidence = raw.get("confidence")
    if confidence not in CONFIDENCE:
        raise MealError(f"confidence must be one of {', '.join(CONFIDENCE)}")
    when = eaten_at(raw.get("eatenAt"), zone, now)
    payload = {"title": text(raw.get("title"), "title", 120, required=True), "items": normalize_items(raw.get("items"), root, stored),
               "confidence": confidence, "assumptions": text(raw.get("assumptions"), "assumptions", 600),
               "thread": text(raw.get("thread"), "thread", 300), "model": text(raw.get("model"), "model", 120)}
    return {"domain": "food", "type": kind, "occurredAt": when.isoformat(timespec="seconds"), "source": "meals",
            "externalId": text(raw.get("captureId"), "captureId", 64), "payload": payload,
            "note": text(raw.get("note"), "note", 2_000)}


def view(event: dict) -> dict:
    """An entry as the meal commands print it; totals are computed here, never stored."""
    base = {"schemaVersion": event["schemaVersion"], "event": event["event"], "id": event["id"],
            "recordedAt": event["recordedAt"], "day": event["day"]}
    if event["event"] == "removed":
        return base
    payload = event["payload"]
    return {**base, "eatenAt": event["occurredAt"], "kind": event["type"], "title": payload["title"],
            "items": payload["items"], "totals": health.entry_totals(event), "confidence": payload["confidence"],
            "assumptions": payload.get("assumptions"), "note": event["note"],
            "source": {"captureId": event["externalId"], "thread": payload.get("thread")},
            "estimator": {"model": payload.get("model")}}


class Meals(health.Log):
    """The health log, seen as meals: only food entries, and a capture is one entry."""

    def _meal(self, entry_id: str) -> dict:
        before = self.entries.get(entry_id)
        if not before or before["domain"] != "food":
            raise MealError(f"no entry {entry_id}")
        return before

    def add(self, raw) -> dict:
        body = food_event(raw, self.zone, self.now, self.root)
        try:
            return super().add(body)
        except health.Duplicate as duplicate:
            held = duplicate.existing["id"]
            raise MealError(f"capture {body['externalId']} is already logged as {held}; use revise {held}") from None

    def revise(self, entry_id: str, raw) -> dict:
        before = self._meal(entry_id)
        if not isinstance(raw, dict):
            raise MealError("the entry must be a JSON object")
        # A revision restates the entry; where it came from carries over unless restated.
        carried = {"captureId": before["externalId"], "thread": before["payload"].get("thread"), "note": before["note"]}
        body = food_event({**{k: v for k, v in carried.items() if v}, **raw}, self.zone, self.now, self.root,
                          tuple(before["payload"]["items"]))
        try:
            return super().revise(entry_id, body)
        except health.Duplicate as duplicate:
            held = duplicate.existing["id"]
            raise MealError(f"capture {body['externalId']} is already logged as {held}; use revise {held}") from None

    def remove(self, entry_id: str) -> dict:
        self._meal(entry_id)
        return super().remove(entry_id)


def day_view(entries: dict[str, dict], day: str) -> dict:
    rows = sorted((e for e in entries.values() if e["domain"] == "food" and e["day"] == day and health.visible(e, False)),
                  key=lambda e: (e["occurredAt"], e["id"]))
    return {"day": day, "entries": [view(e) for e in rows], "totals": health.total([health.entry_totals(e) for e in rows]), "count": len(rows)}


def parse_day(value: str | None, zone: ZoneInfo, now: datetime) -> str:
    try:
        return health.parse_day(value, zone, now)
    except health.HealthError as error:
        raise MealError(str(error)) from error


def main(argv: list[str] | None = None, stdin=sys.stdin, stdout=sys.stdout, now: datetime | None = None) -> int:
    parser = argparse.ArgumentParser(description="The owner's meal log.")
    parser.add_argument("--tz", default=os.environ.get("HUMANWARE_TIME_ZONE") or os.environ.get("TZ"),
                        help="IANA time zone that decides which day a meal belongs to")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("add", help="log an entry read as JSON from standard input")
    revise = commands.add_parser("revise", help="replace an entry with JSON from standard input")
    revise.add_argument("id")
    commands.add_parser("remove", help="remove an entry").add_argument("id")
    commands.add_parser("day", help="a day's entries and totals").add_argument("day", nargs="?")
    span = commands.add_parser("range", help="totals for each day from one day through another")
    span.add_argument("first")
    span.add_argument("last")
    args = parser.parse_args(argv)
    try:
        if not args.tz:
            raise MealError("name the time zone with --tz or HUMANWARE_TIME_ZONE")
        try:
            zone = ZoneInfo(args.tz)
        except Exception as error:
            raise MealError(f"unknown time zone {args.tz}") from error
        root = health.data_root()
        moment = (now or datetime.now(zone)).astimezone(zone)
        if args.command in ("add", "revise", "remove"):
            try:
                raw = json.load(stdin) if args.command != "remove" else None
            except (ValueError, RecursionError) as error:
                raise MealError(f"standard input is not JSON: {error}") from error
            with Meals(root, zone, moment) as log:
                record = log.add(raw) if args.command == "add" else log.revise(args.id, raw) if args.command == "revise" else log.remove(args.id)
            events, unreadable = health.read_events(root)
            result = {"entry": view(record), "day": {k: v for k, v in day_view(health.current(events)[0], record["day"]).items() if k != "entries"}}
            if args.command != "remove" and any("food" in item for item in record["payload"]["items"]):
                damaged = foods.read_events(root)[1]
                if damaged:
                    # A lost revision means these numbers may come from an older version of a food.
                    result["catalogUnreadableLines"] = damaged
        elif args.command == "day":
            events, unreadable = health.read_events(root)
            result = day_view(health.current(events)[0], parse_day(args.day, zone, moment))
        else:
            first, last = date.fromisoformat(parse_day(args.first, zone, moment)), date.fromisoformat(parse_day(args.last, zone, moment))
            if last < first or (last - first).days > 366:
                raise MealError("a range runs forward and covers at most a year")
            events, unreadable = health.read_events(root)
            entries = health.current(events)[0]
            result = {"days": [{k: v for k, v in day_view(entries, (first + timedelta(days=n)).isoformat()).items() if k != "entries"}
                               for n in range((last - first).days + 1)]}
        if unreadable:
            # Said every time, so a damaged log is never mistaken for a light day.
            result["unreadableLines"] = unreadable
    except MealError as error:
        print(f"meals: {error}", file=sys.stderr)
        return 2
    except OSError as error:
        print(f"meals: the log could not be read or written: {error}", file=sys.stderr)
        return 1
    json.dump(result, stdout, ensure_ascii=False, indent=2)
    stdout.write("\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
