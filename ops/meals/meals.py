#!/usr/bin/env python3
"""The meal log: what the owner ate and drank, as an agent estimated it from a capture.

The procedure an agent follows and the commands are in README.md beside this file.
Entries are append-only JSON lines under the data root; a correction or a removal is
a new line that supersedes the earlier one. The agent supplies the items and their
numbers; every total here is arithmetic, never a model's. Standard library only.
"""
from __future__ import annotations

import argparse
from datetime import date, datetime, timedelta
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import sys
from zoneinfo import ZoneInfo

sys.dont_write_bytecode = True

SCHEMA_VERSION = 1
KINDS = ("meal", "snack", "drink")
CONFIDENCE = ("low", "medium", "high")
EVENTS = ("logged", "revised", "removed")
# Per item and summed per entry and per day. Only kcal and the three macros are required.
REQUIRED = ("kcal", "proteinG", "carbsG", "fatG")
OPTIONAL = ("fiberG", "sugarG", "saturatedFatG", "sodiumMg", "alcoholG", "caffeineMg", "waterMl")
NUTRIENTS = REQUIRED + OPTIONAL
LIMITS = {"kcal": 10_000, "sodiumMg": 50_000, "caffeineMg": 5_000, "waterMl": 10_000}


class MealError(Exception):
    """A refusal with a message for the agent."""


def data_root() -> Path:
    root = os.environ.get("HUMANWARE_DATA_ROOT")
    if not root:
        raise MealError("HUMANWARE_DATA_ROOT is not set")
    return Path(root)


def log_dir(root: Path) -> Path:
    return root / "evidence" / "meals" / "events"


def text(value, field: str, limit: int, required: bool = False) -> str | None:
    if value is None or (isinstance(value, str) and not value.strip()):
        if required:
            raise MealError(f"{field} is required")
        return None
    if not isinstance(value, str):
        raise MealError(f"{field} must be text")
    cleaned = " ".join(value.split())
    if len(cleaned) > limit:
        raise MealError(f"{field} is longer than {limit} characters")
    return cleaned


def amount(value, field: str, nutrient: str) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
        raise MealError(f"{field} must be a number")
    if value < 0 or value > LIMITS.get(nutrient, 2_000):
        raise MealError(f"{field} is out of range")
    return round(float(value), 1)


def normalize_items(raw) -> list[dict]:
    if not isinstance(raw, list) or not raw or len(raw) > 40:
        raise MealError("items must be a list of 1 to 40 foods or drinks")
    items = []
    for index, entry in enumerate(raw, 1):
        if not isinstance(entry, dict):
            raise MealError(f"items[{index}] must be an object")
        unknown = set(entry) - {"name", "amount", *NUTRIENTS}
        if unknown:
            raise MealError(f"items[{index}] has unknown fields: {', '.join(sorted(unknown))}")
        item = {"name": text(entry.get("name"), f"items[{index}].name", 120, required=True),
                "amount": text(entry.get("amount"), f"items[{index}].amount", 120)}
        for nutrient in NUTRIENTS:
            if nutrient in entry and entry[nutrient] is not None:
                item[nutrient] = amount(entry[nutrient], f"items[{index}].{nutrient}", nutrient)
            elif nutrient in REQUIRED:
                raise MealError(f"items[{index}].{nutrient} is required")
        items.append(item)
    return items


def total(rows: list[dict]) -> dict:
    """Sums each nutrient over rows; an optional nutrient no row carries is left out."""
    sums = {}
    for nutrient in NUTRIENTS:
        values = [row[nutrient] for row in rows if nutrient in row]
        if values or nutrient in REQUIRED:
            sums[nutrient] = round(sum(values), 1)
    return sums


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


def normalize(raw, zone: ZoneInfo, now: datetime) -> dict:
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
    items = normalize_items(raw.get("items"))
    return {
        "eatenAt": when.isoformat(timespec="seconds"), "day": when.date().isoformat(), "kind": kind,
        "title": text(raw.get("title"), "title", 120, required=True), "items": items, "totals": total(items),
        "confidence": confidence, "assumptions": text(raw.get("assumptions"), "assumptions", 600),
        "note": text(raw.get("note"), "note", 2_000),
        "source": {"captureId": text(raw.get("captureId"), "captureId", 64), "thread": text(raw.get("thread"), "thread", 300)},
        "estimator": {"model": text(raw.get("model"), "model", 120)},
    }


def read_events(root: Path) -> tuple[list[dict], int]:
    """Every event on file, and how many lines could not be read.

    A line cut short by a crash or a full disk is counted and passed over, so one
    torn write never takes the rest of the log with it.
    """
    directory = log_dir(root)
    events, unreadable = [], 0
    for path in sorted(directory.glob("*.jsonl")) if directory.is_dir() else []:
        with path.open(encoding="utf-8", errors="replace") as handle:
            for line in handle:
                if not line.strip():
                    continue
                try:
                    event = json.loads(line)
                    if not isinstance(event, dict) or not isinstance(event.get("id"), str) or event.get("event") not in EVENTS:
                        raise ValueError("not an event")
                except ValueError:
                    unreadable += 1
                    continue
                events.append(event)
    return events, unreadable


def current(events: list[dict]) -> dict[str, dict]:
    """The entries that stand: the latest revision of each, without the removed ones."""
    entries: dict[str, dict] = {}
    for event in events:
        if event["event"] == "removed":
            entries.pop(event["id"], None)
        else:
            entries[event["id"]] = event
    return entries


def append(root: Path, event: dict) -> None:
    directory = log_dir(root)
    directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    path = directory / f"{event['recordedAt'][:7]}.jsonl"
    # A line a crash cut short has no newline; the next event must not be joined onto it.
    torn = path.exists() and path.stat().st_size > 0 and path.read_bytes()[-1:] != b"\n"
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600), "a", encoding="utf-8") as handle:
        handle.write(("\n" if torn else "") + json.dumps(event, ensure_ascii=False, separators=(",", ":")) + "\n")
        handle.flush()
        os.fsync(handle.fileno())


class Log:
    """One writer at a time, so two turns never give two entries one id or miss a duplicate."""

    def __init__(self, root: Path, zone: ZoneInfo, now: datetime | None = None):
        self.root, self.zone = root, zone
        self.now = (now or datetime.now(zone)).astimezone(zone)

    def __enter__(self):
        directory = log_dir(self.root)
        directory.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.lock = open(directory / ".lock", "w")
        fcntl.flock(self.lock, fcntl.LOCK_EX)
        self.entries = current(read_events(self.root)[0])
        return self

    def __exit__(self, *_):
        self.lock.close()

    def _write(self, event: str, entry_id: str, body: dict) -> dict:
        record = {"schemaVersion": SCHEMA_VERSION, "event": event, "id": entry_id,
                  "recordedAt": self.now.isoformat(timespec="seconds"), **body}
        append(self.root, record)
        return record

    def add(self, raw) -> dict:
        body = normalize(raw, self.zone, self.now)
        capture = body["source"]["captureId"]
        self._once(capture, None)
        seed = json.dumps([body["eatenAt"], body["title"], capture, self.now.isoformat()])
        return self._write("logged", "meal-" + hashlib.sha256(seed.encode()).hexdigest()[:10], body)

    def revise(self, entry_id: str, raw) -> dict:
        before = self.entries.get(entry_id)
        if not before:
            raise MealError(f"no entry {entry_id}")
        if not isinstance(raw, dict):
            raise MealError("the entry must be a JSON object")
        # A revision restates the entry; where it came from carries over unless restated.
        carried = {"captureId": before["source"]["captureId"], "thread": before["source"]["thread"], "note": before["note"]}
        body = normalize({**{k: v for k, v in carried.items() if v}, **raw}, self.zone, self.now)
        self._once(body["source"]["captureId"], entry_id)
        return self._write("revised", entry_id, body)

    def _once(self, capture: str | None, entry_id: str | None) -> None:
        """A capture is one entry: a turn that runs twice must not log the meal twice."""
        existing = capture and next((e for e in self.entries.values() if e["source"]["captureId"] == capture and e["id"] != entry_id), None)
        if existing:
            raise MealError(f"capture {capture} is already logged as {existing['id']}; use revise {existing['id']}")

    def remove(self, entry_id: str) -> dict:
        before = self.entries.get(entry_id)
        if not before:
            raise MealError(f"no entry {entry_id}")
        return self._write("removed", entry_id, {"day": before["day"]})


def day_view(entries: dict[str, dict], day: str) -> dict:
    rows = sorted((e for e in entries.values() if e["day"] == day), key=lambda e: e["eatenAt"])
    return {"day": day, "entries": rows, "totals": total([e["totals"] for e in rows]), "count": len(rows)}


def parse_day(value: str | None, zone: ZoneInfo, now: datetime) -> str:
    if value in (None, "today"):
        return now.astimezone(zone).date().isoformat()
    if value == "yesterday":
        return (now.astimezone(zone).date() - timedelta(days=1)).isoformat()
    try:
        return date.fromisoformat(value).isoformat()
    except ValueError as error:
        raise MealError("a day is YYYY-MM-DD, today, or yesterday") from error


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
        root = data_root()
        moment = (now or datetime.now(zone)).astimezone(zone)
        if args.command in ("add", "revise", "remove"):
            try:
                raw = json.load(stdin) if args.command != "remove" else None
            except json.JSONDecodeError as error:
                raise MealError(f"standard input is not JSON: {error}") from error
            with Log(root, zone, moment) as log:
                record = log.add(raw) if args.command == "add" else log.revise(args.id, raw) if args.command == "revise" else log.remove(args.id)
            events, unreadable = read_events(root)
            result = {"entry": record, "day": {k: v for k, v in day_view(current(events), record["day"]).items() if k != "entries"}}
        elif args.command == "day":
            events, unreadable = read_events(root)
            result = day_view(current(events), parse_day(args.day, zone, moment))
        else:
            first, last = date.fromisoformat(parse_day(args.first, zone, moment)), date.fromisoformat(parse_day(args.last, zone, moment))
            if last < first or (last - first).days > 366:
                raise MealError("a range runs forward and covers at most a year")
            events, unreadable = read_events(root)
            entries = current(events)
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
