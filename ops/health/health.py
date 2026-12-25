#!/usr/bin/env python3
"""The health event log: one append-only record of what happened to the owner's body.

Meals, sleep, readiness, activity, heart, weight, blood pressure, workouts, check-ins
and the rest are events in one log under the data root. A correction or a removal is a
new line that supersedes the earlier one; nothing is edited in place. Every total is
arithmetic done here, never a model's. Standard library only. README.md beside this
file has the commands and the storage layout.
"""
from __future__ import annotations

import argparse
from calendar import monthrange
from datetime import date, datetime, timedelta
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import re
import sqlite3
import sys
from zoneinfo import ZoneInfo

sys.dont_write_bytecode = True

SCHEMA_VERSION = 1
EVENTS = ("logged", "revised", "removed")
DOMAINS = ("food", "sleep", "readiness", "activity", "heart", "weight", "body_measurement",
           "blood_pressure", "workout", "checkin", "sensation", "medication", "fast", "metric", "private")
PRIVACY = ("normal", "private")
# Food: summed per entry and per day. Only kcal and the three macros are always shown.
REQUIRED_NUTRIENTS = ("kcal", "proteinG", "carbsG", "fatG")
NUTRIENTS = REQUIRED_NUTRIENTS + ("fiberG", "sugarG", "saturatedFatG", "sodiumMg", "alcoholG", "caffeineMg", "waterMl")
NUTRIENT_LIMITS = {"kcal": 10_000, "sodiumMg": 50_000, "caffeineMg": 5_000, "waterMl": 10_000}
# The other numbers a domain's payload carries that get summed or averaged: (lowest, highest).
# A listed field that is present must be a number in range; any other payload field is kept as is.
DAY = 86_400
NUMBERS = {
    "sleep": {"totalSleepSeconds": (0, 2 * DAY), "deepSleepSeconds": (0, 2 * DAY), "remSleepSeconds": (0, 2 * DAY),
              "lightSleepSeconds": (0, 2 * DAY), "awakeSeconds": (0, 2 * DAY), "timeInBedSeconds": (0, 2 * DAY),
              "latencySeconds": (0, 2 * DAY), "efficiency": (0, 100), "score": (0, 100)},
    "readiness": {"score": (0, 100), "temperatureDeviation": (-20, 20)},
    "activity": {"score": (0, 100), "steps": (0, 1_000_000), "activeCalories": (0, 50_000), "totalCalories": (0, 50_000)},
    "heart": {"restingHeartRate": (20, 250), "averageHeartRate": (20, 250), "averageHrv": (0, 1_000), "pulseBpm": (20, 300)},
    "weight": {"weightKg": (1, 700)},
    "body_measurement": {"fatMassKg": (0, 700), "fatFreeMassKg": (0, 700), "muscleMassKg": (0, 700),
                         "boneMassKg": (0, 700), "hydrationKg": (0, 700), "fatRatioPct": (0, 100)},
    "blood_pressure": {"systolic": (30, 300), "diastolic": (20, 200), "pulseBpm": (20, 300)},
    "workout": {"durationSeconds": (0, 2 * DAY), "calories": (0, 50_000), "distanceMeters": (0, 1_000_000)},
}
REQUIRED = {"weight": ("weightKg",), "blood_pressure": ("systolic", "diastolic")}
BP_SESSION_GAP = timedelta(minutes=10)
SOURCE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,31}$")
TYPE = re.compile(r"^[a-z0-9][a-z0-9_]{0,39}$")


class HealthError(Exception):
    """A refusal with a message for the agent."""


class Duplicate(HealthError):
    """The same source and externalId is already on file; `existing` is the standing entry."""

    def __init__(self, existing: dict):
        super().__init__(f"{existing['source']} {existing['externalId']} is already logged as {existing['id']}")
        self.existing = existing


class Unchanged(HealthError):
    """A revision restates the standing entry exactly, so no evidence line is needed."""

    def __init__(self, existing: dict):
        super().__init__(f"{existing['id']} already has those values")
        self.existing = existing


def data_root() -> Path:
    root = os.environ.get("HUMANWARE_DATA_ROOT")
    if not root:
        raise HealthError("HUMANWARE_DATA_ROOT is not set")
    return Path(root)


def log_dir(root: Path) -> Path:
    return root / "evidence" / "health" / "events"


def index_path(root: Path) -> Path:
    return root / "generated" / "indexes" / "health" / "index.sqlite"


def text(value, field: str, limit: int, required: bool = False) -> str | None:
    if value is None or (isinstance(value, str) and not value.strip()):
        if required:
            raise HealthError(f"{field} is required")
        return None
    if not isinstance(value, str):
        raise HealthError(f"{field} must be text")
    cleaned = " ".join(value.split())
    if len(cleaned) > limit:
        raise HealthError(f"{field} is longer than {limit} characters")
    try:
        cleaned.encode("utf-8")
    except UnicodeEncodeError as error:
        raise HealthError(f"{field} is not text that can be stored") from error
    return cleaned


def number(value, field: str, low: float, high: float) -> float:
    try:
        finite = not isinstance(value, bool) and isinstance(value, (int, float)) and math.isfinite(value)
    except OverflowError:  # an integer too large to be a float
        finite = False
    if not finite:
        raise HealthError(f"{field} must be a number")
    if value < low or value > high:
        raise HealthError(f"{field} is out of range")
    return value


def nutrient_amount(value, field: str, nutrient: str) -> float:
    return round(float(number(value, field, 0, NUTRIENT_LIMITS.get(nutrient, 2_000))), 1)


def food_items(raw) -> list[dict]:
    """Items as stored: each nutrient that is present is a rounded number in range."""
    if not isinstance(raw, list) or not raw or len(raw) > 40:
        raise HealthError("payload.items must be a list of 1 to 40 foods or drinks")
    items = []
    for index, entry in enumerate(raw, 1):
        if not isinstance(entry, dict):
            raise HealthError(f"payload.items[{index}] must be an object")
        item = dict(entry)
        for nutrient in NUTRIENTS:
            if item.get(nutrient) is not None:
                item[nutrient] = nutrient_amount(item[nutrient], f"payload.items[{index}].{nutrient}", nutrient)
            else:
                item.pop(nutrient, None)
        items.append(item)
    return items


def check_payload(domain: str, raw) -> dict:
    """Validates only what protects arithmetic; every other payload field is allowed."""
    if raw is None:
        raw = {}
    if not isinstance(raw, dict):
        raise HealthError("payload must be an object")
    payload = dict(raw)
    if domain == "food":
        payload["items"] = food_items(payload.get("items"))
    for field in REQUIRED.get(domain, ()):
        if payload.get(field) is None:
            raise HealthError(f"payload.{field} is required for {domain}")
    for field, (low, high) in NUMBERS.get(domain, {}).items():
        if payload.get(field) is not None:
            number(payload[field], f"payload.{field}", low, high)
        else:
            payload.pop(field, None)
    return payload


def when(value, zone: ZoneInfo, now: datetime) -> datetime:
    if not isinstance(value, str):
        raise HealthError("occurredAt is required: ISO 8601")
    try:
        moment = datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
    except ValueError as error:
        raise HealthError("occurredAt is not ISO 8601") from error
    moment = (moment.replace(tzinfo=zone) if moment.tzinfo is None else moment).astimezone(zone)
    if moment > now + timedelta(minutes=5):
        raise HealthError("occurredAt is in the future")
    return moment


def normalize(raw, zone: ZoneInfo, now: datetime) -> dict:
    """An entry as stored, without its id or recordedAt."""
    if not isinstance(raw, dict):
        raise HealthError("the event must be a JSON object")
    unknown = set(raw) - {"domain", "type", "occurredAt", "day", "source", "externalId", "payload", "privacy", "note"}
    if unknown:
        raise HealthError(f"unknown fields: {', '.join(sorted(unknown))}")
    domain = raw.get("domain")
    if domain not in DOMAINS:
        raise HealthError(f"domain must be one of {', '.join(DOMAINS)}")
    kind = text(raw.get("type"), "type", 40, required=True)
    if not TYPE.match(kind):
        raise HealthError("type is lowercase letters, digits and underscores")
    source = text(raw.get("source"), "source", 32, required=True)
    if not SOURCE.match(source):
        raise HealthError("source is lowercase letters, digits, - and _")
    privacy = raw.get("privacy", "normal")
    if privacy not in PRIVACY:
        raise HealthError(f"privacy must be one of {', '.join(PRIVACY)}")
    moment = when(raw.get("occurredAt"), zone, now)
    day = raw.get("day") or moment.date().isoformat()
    try:
        day = date.fromisoformat(day).isoformat()
    except (TypeError, ValueError) as error:
        raise HealthError("day is YYYY-MM-DD") from error
    return {"occurredAt": moment.isoformat(timespec="seconds"), "day": day, "domain": domain, "type": kind,
            "source": source, "externalId": text(raw.get("externalId"), "externalId", 128),
            "payload": check_payload(domain, raw.get("payload")),
            "privacy": "private" if domain == "private" else privacy, "note": text(raw.get("note"), "note", 2_000)}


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
                    if event["event"] != "removed" and (event.get("domain") not in DOMAINS or not isinstance(event.get("payload"), dict)):
                        raise ValueError("not an entry")
                except ValueError:
                    unreadable += 1
                    continue
                events.append(event)
    return events, unreadable


def current(events: list[dict]) -> tuple[dict[str, dict], set[tuple[str, str]]]:
    """The entries that stand: the latest revision of each, without the removed ones.

    Also the (source, externalId) pairs whose entry was removed, so an importer
    does not bring back what the owner removed.
    """
    entries: dict[str, dict] = {}
    removed: set[tuple[str, str]] = set()
    for event in events:
        key = (event.get("source"), event.get("externalId"))
        if event["event"] == "removed":
            entries.pop(event["id"], None)
            if key[0] and key[1]:
                removed.add(key)
        else:
            entries[event["id"]] = event
            removed.discard(key)
    return entries, removed


def append(root: Path, event: dict) -> None:
    append_line(log_dir(root) / f"{event['recordedAt'][:7]}.jsonl", event)


def append_line(path: Path, event: dict) -> None:
    """One event as one durable line at the end of an append-only file, mode 0600."""
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    # A line a crash cut short has no newline; the next event must not be joined onto it.
    torn = False
    if path.exists() and path.stat().st_size > 0:
        with path.open("rb") as existing:  # the last byte only: the file can be hundreds of megabytes
            existing.seek(-1, os.SEEK_END)
            torn = existing.read(1) != b"\n"
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600), "a", encoding="utf-8") as handle:
        handle.write(("\n" if torn else "") + json.dumps(event, ensure_ascii=False, separators=(",", ":")) + "\n")
        handle.flush()
        os.fsync(handle.fileno())


def writer_lock(root: Path):
    directory = log_dir(root)
    directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    lock = open(directory / ".lock", "w")
    fcntl.flock(lock, fcntl.LOCK_EX)
    return lock


class Log:
    """One writer at a time, so two turns never give two entries one id or miss a duplicate."""

    def __init__(self, root: Path, zone: ZoneInfo, now: datetime | None = None):
        self.root, self.zone = root, zone
        self.now = (now or datetime.now(zone)).astimezone(zone)

    def __enter__(self):
        self.lock = writer_lock(self.root)
        self.changed = False
        events, self.unreadable = read_events(self.root)
        self.entries, self.removed = current(events)
        self.ids = {event["id"] for event in events}
        self.held = {(e["source"], e["externalId"]): e for e in self.entries.values() if e.get("source") and e.get("externalId")}
        return self

    def __exit__(self, *_):
        try:
            if self.changed:
                _rebuild_locked(self.root)
        except (OSError, sqlite3.Error) as error:
            # The append has already committed. Reporting a failed capture risks a duplicate.
            print(f"health: log saved; index refresh failed: {error}", file=sys.stderr)
        finally:
            self.lock.close()

    def key(self, source, external_id, ignoring: str | None = None):
        """The standing entry that holds a source's own id, if any."""
        entry = self.held.get((source, external_id)) if source and external_id else None
        return entry if entry and entry["id"] != ignoring else None

    def _write(self, event: str, entry_id: str, body: dict, recorded_at: str | None = None) -> dict:
        record = {"schemaVersion": SCHEMA_VERSION, "event": event, "id": entry_id,
                  "recordedAt": recorded_at or self.now.isoformat(timespec="seconds"), **body}
        append(self.root, record)
        self.changed = True
        self.ids.add(entry_id)
        before = self.entries.get(entry_id)
        if before and self.held.get((before["source"], before["externalId"]), {}).get("id") == entry_id:
            del self.held[(before["source"], before["externalId"])]
        if event != "removed" and body.get("source") and body.get("externalId"):
            self.held[(body["source"], body["externalId"])] = record
        if event == "removed":
            self.entries.pop(entry_id, None)
            if body.get("source") and body.get("externalId"):
                self.removed.add((body["source"], body["externalId"]))
        else:
            self.entries[entry_id] = record
            self.removed.discard((body["source"], body["externalId"]))
        return record

    def _new_id(self, body: dict) -> str:
        prefix = "meal" if body["domain"] == "food" else body["domain"]
        if body["externalId"]:
            seeds = [json.dumps([body["source"], body["externalId"]])]
        else:
            seeds = [json.dumps([body["occurredAt"], body["type"], body["source"], body["note"], self.now.isoformat()])]
        seeds.append(seeds[0] + self.now.isoformat() + "again")
        for seed in seeds:
            entry_id = f"{prefix}-{hashlib.sha256(seed.encode()).hexdigest()[:10]}"
            if entry_id not in self.entries:
                return entry_id
        raise HealthError("could not make an id")

    def add(self, raw) -> dict:
        body = normalize(raw, self.zone, self.now)
        existing = self.key(body["source"], body["externalId"])
        if existing:
            raise Duplicate(existing)
        return self._write("logged", self._new_id(body), body)

    def revise(self, entry_id: str, raw, source: str | None = None) -> dict:
        before = self.entries.get(entry_id)
        # A caller limited to one source (--source) cannot tell another source's entry from a missing one.
        if not before or (source and before["source"] != source):
            raise HealthError(f"no entry {entry_id}")
        if not isinstance(raw, dict):
            raise HealthError("the event must be a JSON object")
        # A revision names what changes; the rest, and where the entry came from, carries over.
        carried = {k: before[k] for k in ("domain", "type", "source", "externalId", "privacy", "note", "payload")}
        if "occurredAt" not in raw and "day" not in raw:
            carried.update(occurredAt=before["occurredAt"], day=before["day"])
        elif "occurredAt" not in raw:
            carried["occurredAt"] = before["occurredAt"]
        body = normalize({**{k: v for k, v in carried.items() if v is not None}, **raw}, self.zone, self.now)
        if body["domain"] != before["domain"]:
            raise HealthError("an entry keeps its domain; remove it and log a new one")
        existing = self.key(body["source"], body["externalId"], ignoring=entry_id)
        if existing:
            raise Duplicate(existing)
        fields = ("occurredAt", "day", "domain", "type", "source", "externalId", "payload", "privacy", "note")
        if all(before[field] == body[field] for field in fields):
            raise Unchanged(before)
        return self._write("revised", entry_id, body)

    def remove(self, entry_id: str) -> dict:
        before = self.entries.get(entry_id)
        if not before:
            raise HealthError(f"no entry {entry_id}")
        return self._write("removed", entry_id, {k: before[k] for k in ("domain", "day", "source", "externalId")})

    def upsert(self, raw) -> tuple[dict | None, str]:
        """For importers: create the entry, revise it if the provider changed it, else do nothing.

        Returns the entry and one of created, revised, unchanged, removed. An entry the
        owner removed stays removed, and what the owner set on an imported entry
        (privacy, note) is kept when the provider's numbers change.
        """
        body = normalize(raw, self.zone, self.now)
        existing = self.key(body["source"], body["externalId"])
        if not existing:
            if (body["source"], body["externalId"]) in self.removed:
                return None, "removed"
            return self._write("logged", self._new_id(body), body), "created"
        fields = ("occurredAt", "day", "type", "payload")
        if all(existing[k] == body[k] for k in fields):
            return existing, "unchanged"
        return self._write("revised", existing["id"], {**body, "privacy": existing["privacy"], "note": existing["note"]}), "revised"


def visible(entry: dict, include_private: bool) -> bool:
    return include_private or not (entry["privacy"] == "private" or entry["domain"] == "private")


def standing(root: Path, include_private: bool = False) -> tuple[list[dict], int]:
    """The entries that stand, oldest first, without private ones unless asked."""
    events, unreadable = read_events(root)
    entries = [e for e in current(events)[0].values() if visible(e, include_private)]
    return sorted(entries, key=lambda e: (e["occurredAt"], e["id"])), unreadable


# Arithmetic. Each function takes standing entries and returns what a day or a night adds up to.

def total(rows: list[dict]) -> dict:
    """Sums each nutrient over rows; an optional nutrient no row carries is left out."""
    sums = {}
    for nutrient in NUTRIENTS:
        values = [row[nutrient] for row in rows if nutrient in row]
        if values or nutrient in REQUIRED_NUTRIENTS:
            sums[nutrient] = round(sum(values), 1)
    return sums


def entry_totals(entry: dict) -> dict:
    return total(entry["payload"]["items"])


def food_day(entries: list[dict], day: str) -> dict:
    rows = [e for e in entries if e["domain"] == "food" and e["day"] == day]
    return {"day": day, "count": len(rows), "totals": total([entry_totals(e) for e in rows])}


def sleep_night(entries: list[dict], day: str) -> dict | None:
    periods = [e for e in entries if e["domain"] == "sleep" and e["type"] == "period" and e["day"] == day]
    # One night written by two sources (a ring and Apple Health) is still one night: the source with the most sleep stands.
    asleep = {s: sum(e["payload"].get("totalSleepSeconds", 0) for e in periods if e["source"] == s) for s in sorted({e["source"] for e in periods})}
    keep = max(asleep, key=asleep.get) if len(asleep) > 1 else None
    rows = [e["payload"] for e in periods if keep is None or e["source"] == keep]
    score = next((e["payload"].get("score") for e in entries if e["domain"] == "sleep" and e["type"] == "score" and e["day"] == day), None)
    if not rows and score is None:
        return None
    fields = ("totalSleepSeconds", "deepSleepSeconds", "remSleepSeconds", "lightSleepSeconds", "awakeSeconds", "timeInBedSeconds")
    night = {"day": day, "periods": len(rows), "score": score}
    for field in fields:
        values = [r[field] for r in rows if field in r]
        night[field] = sum(values) if values else None
    night["mainSleepSeconds"] = sum(r.get("totalSleepSeconds", 0) for r in rows if r.get("sleepType") == "long_sleep") or None
    efficiency = [r["efficiency"] for r in rows if "efficiency" in r]
    night["efficiency"] = round(sum(efficiency) / len(efficiency), 1) if efficiency else None
    return night


def weight_series(entries: list[dict]) -> list[dict]:
    return [{"day": e["day"], "occurredAt": e["occurredAt"], "weightKg": e["payload"]["weightKg"], "source": e["source"]}
            for e in entries if e["domain"] == "weight"]


def bp_sessions(entries: list[dict]) -> list[dict]:
    """Readings within ten minutes of the one before are one session; each session is averaged."""
    sessions: list[list[dict]] = []
    for entry in (e for e in entries if e["domain"] == "blood_pressure"):
        last = sessions[-1][-1] if sessions else None
        if last and datetime.fromisoformat(entry["occurredAt"]) - datetime.fromisoformat(last["occurredAt"]) <= BP_SESSION_GAP:
            sessions[-1].append(entry)
        else:
            sessions.append([entry])
    result = []
    for group in sessions:
        pulses = [e["payload"]["pulseBpm"] for e in group if "pulseBpm" in e["payload"]]
        result.append({"day": group[0]["day"], "startedAt": group[0]["occurredAt"], "readings": len(group),
                       "systolic": round(sum(e["payload"]["systolic"] for e in group) / len(group), 1),
                       "diastolic": round(sum(e["payload"]["diastolic"] for e in group) / len(group), 1),
                       "pulseBpm": round(sum(pulses) / len(pulses), 1) if pulses else None})
    return result


def day_summary(entries: list[dict], day: str) -> dict:
    rows = [e for e in entries if e["day"] == day]
    return {"day": day, "count": len(rows), "food": food_day(rows, day), "sleep": sleep_night(rows, day),
            "weight": weight_series(rows), "bloodPressure": bp_sessions(rows),
            "domains": {d: sum(1 for e in rows if e["domain"] == d) for d in DOMAINS if any(e["domain"] == d for e in rows)}}


# The SQLite view: built from the event files, never an authority. Private entries are never in it.

TABLES = """
CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);
CREATE TABLE events (id TEXT PRIMARY KEY, recorded_at TEXT, occurred_at TEXT, day TEXT, domain TEXT, type TEXT,
                     source TEXT, external_id TEXT, privacy TEXT, note TEXT, payload TEXT);
CREATE INDEX events_day ON events (day, domain);
CREATE TABLE food_day (day TEXT PRIMARY KEY, entries INTEGER, kcal REAL, protein_g REAL, carbs_g REAL, fat_g REAL,
                       fiber_g REAL, sugar_g REAL, saturated_fat_g REAL, sodium_mg REAL, alcohol_g REAL,
                       caffeine_mg REAL, water_ml REAL);
CREATE TABLE sleep_night (day TEXT PRIMARY KEY, periods INTEGER, score REAL, total_sleep_s REAL, deep_s REAL, rem_s REAL,
                          light_s REAL, awake_s REAL, time_in_bed_s REAL, main_sleep_s REAL, efficiency REAL);
CREATE TABLE weight_series (occurred_at TEXT, day TEXT, weight_kg REAL, source TEXT);
CREATE TABLE bp_session (started_at TEXT PRIMARY KEY, day TEXT, readings INTEGER, systolic REAL, diastolic REAL, pulse_bpm REAL);
"""
FOOD_COLUMNS = dict(zip(NUTRIENTS, ("kcal", "protein_g", "carbs_g", "fat_g", "fiber_g", "sugar_g", "saturated_fat_g",
                                    "sodium_mg", "alcohol_g", "caffeine_mg", "water_ml")))


def fingerprint(root: Path) -> str:
    directory = log_dir(root)
    files = sorted(directory.glob("*.jsonl")) if directory.is_dir() else []
    return hashlib.sha256(json.dumps([[p.name, p.stat().st_size] for p in files]).encode()).hexdigest()[:16]


def rebuild(root: Path) -> dict:
    """Rebuilds the index from the event files and swaps it in; the old file is not read."""
    with writer_lock(root):
        return _rebuild_locked(root)


def _rebuild_locked(root: Path) -> dict:
    entries, unreadable = standing(root)
    path = index_path(root)
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    temp = path.with_name(path.name + ".tmp")
    temp.unlink(missing_ok=True)
    temp.touch(mode=0o600)
    connection = sqlite3.connect(temp)
    try:
        connection.executescript(TABLES)
        connection.executemany("INSERT INTO events VALUES (?,?,?,?,?,?,?,?,?,?,?)", [
            (e["id"], e["recordedAt"], e["occurredAt"], e["day"], e["domain"], e["type"], e["source"], e["externalId"],
             e["privacy"], e["note"], json.dumps(e["payload"], ensure_ascii=False, separators=(",", ":"))) for e in entries])
        days = {}
        for entry in entries:
            days.setdefault(entry["day"], []).append(entry)
        for day, rows in days.items():
            food = food_day(rows, day)
            if food["count"]:
                columns = [FOOD_COLUMNS[n] for n in food["totals"]]
                connection.execute(f"INSERT INTO food_day (day, entries, {', '.join(columns)}) VALUES (?, ?{', ?' * len(columns)})",
                                   (day, food["count"], *food["totals"].values()))
            night = sleep_night(rows, day)
            if night:
                connection.execute("INSERT INTO sleep_night VALUES (?,?,?,?,?,?,?,?,?,?,?)", (
                    day, night["periods"], night["score"], night["totalSleepSeconds"], night["deepSleepSeconds"], night["remSleepSeconds"],
                    night["lightSleepSeconds"], night["awakeSeconds"], night["timeInBedSeconds"], night["mainSleepSeconds"], night["efficiency"]))
        connection.executemany("INSERT INTO weight_series VALUES (?,?,?,?)", [(w["occurredAt"], w["day"], w["weightKg"], w["source"]) for w in weight_series(entries)])
        connection.executemany("INSERT INTO bp_session VALUES (?,?,?,?,?,?)", [(s["startedAt"], s["day"], s["readings"], s["systolic"], s["diastolic"], s["pulseBpm"]) for s in bp_sessions(entries)])
        connection.executemany("INSERT INTO meta VALUES (?,?)", [
            ("schemaVersion", str(SCHEMA_VERSION)), ("fingerprint", fingerprint(root)), ("unreadableLines", str(unreadable)),
            ("entries", str(len(entries))), ("note", "Rebuilt by health.py rebuild from evidence/health/events. Not an authority; private entries are never indexed.")])
        connection.commit()
    finally:
        connection.close()
    os.chmod(temp, 0o600)
    os.replace(temp, path)
    return {"index": str(path), "entries": len(entries), "days": len(days)}


def sql(root: Path, statement: str, params: tuple = ()) -> dict:
    path = index_path(root)
    if not path.exists():
        raise HealthError("there is no index yet; run rebuild")
    connection = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
    try:
        connection.row_factory = sqlite3.Row
        # Reading only: no ATTACH of another file, no PRAGMA, no writes.
        allowed = {sqlite3.SQLITE_SELECT, sqlite3.SQLITE_READ, sqlite3.SQLITE_FUNCTION, getattr(sqlite3, "SQLITE_RECURSIVE", 33)}
        connection.set_authorizer(lambda action, *_: sqlite3.SQLITE_OK if action in allowed else sqlite3.SQLITE_DENY)
        try:
            rows = [dict(row) for row in connection.execute(statement, params).fetchmany(1000)]
        except (sqlite3.Error, sqlite3.Warning) as error:
            raise HealthError(f"sql: {error}") from error
        built = dict(connection.execute("SELECT key, value FROM meta").fetchall())
    finally:
        connection.close()
    result = {"rows": rows}
    if int(built["unreadableLines"]):
        result["unreadableLines"] = int(built["unreadableLines"])
    if built.get("fingerprint") != fingerprint(root):
        result["stale"] = "the log has changed since this index was built; run rebuild"
    return result


# One-time move of the old meal log into this one. Delete this section after it has been run.

def migrate_meals(root: Path, zone: ZoneInfo, now: datetime) -> dict:
    """Replays every event of evidence/meals/events into the health log, keeping ids and times.

    The old files are evidence and are only read. Running it again adds nothing.
    """
    directory = root / "evidence" / "meals" / "events"
    old, unreadable = [], 0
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
                old.append(event)
    moved, present, conflicts, last = 0, 0, [], {}
    with Log(root, zone, now) as log:
        filed = {(e["id"], e["recordedAt"], e["event"]) for e in read_events(root)[0]}
        for event in old:
            ident = (event["id"], event.get("recordedAt"), event["event"])
            if event["event"] == "removed":
                before = last.pop(event["id"], {})
                record = {"schemaVersion": SCHEMA_VERSION, "event": "removed", "id": event["id"], "recordedAt": event["recordedAt"],
                          "domain": "food", "day": event.get("day"), "source": "meals", "externalId": before.get("externalId")}
            else:
                source = event.get("source") or {}
                record = {"schemaVersion": SCHEMA_VERSION, "event": event["event"], "id": event["id"], "recordedAt": event["recordedAt"],
                          "occurredAt": event["eatenAt"], "day": event["day"], "domain": "food", "type": event["kind"],
                          "source": "meals", "externalId": source.get("captureId"),
                          "payload": {"title": event["title"], "items": event["items"], "confidence": event["confidence"],
                                      "assumptions": event.get("assumptions"), "thread": source.get("thread"),
                                      "model": (event.get("estimator") or {}).get("model")},
                          "privacy": "normal", "note": event.get("note")}
                last[event["id"]] = record
            if ident in filed:
                present += 1
                continue
            holder = log.key("meals", record["externalId"], ignoring=record["id"]) if record["event"] != "removed" else None
            if holder:
                conflicts.append({"id": event["id"], "captureId": record["externalId"], "heldBy": holder["id"]})
                continue
            log._write(record["event"], record["id"], {k: v for k, v in record.items() if k not in ("schemaVersion", "event", "id", "recordedAt")}, record["recordedAt"])
            filed.add(ident)
            moved += 1
    result = {"migrated": moved, "alreadyThere": present, "conflicts": conflicts}
    if unreadable:
        result["unreadableLines"] = unreadable
    return result


def calendar_bounds(period: str, anchor: date) -> tuple[date, date]:
    if period == "day":
        return anchor, anchor
    if period == "week":
        monday = anchor - timedelta(days=anchor.weekday())
        return monday, monday + timedelta(days=6)
    months = {"month": 1, "quarter": 3, "year": 12}[period]
    first = anchor.month - (anchor.month - 1) % months
    last = first + months - 1
    return date(anchor.year, first, 1), date(anchor.year, last, monthrange(anchor.year, last)[1])


def food_period(root: Path, first: date, last: date, today: date, tracking_start: date | None = None) -> dict:
    """One bounded SQLite snapshot. Unlogged days never enter a denominator."""
    if not 0 <= (last - first).days < 366:
        raise HealthError("a food period must cover 1 to 366 days")
    snapshot = sql(root, """
        SELECT f.*, (SELECT json_group_array(id) FROM events
                     WHERE day=f.day AND domain='food') AS ids
        FROM food_day f WHERE f.day BETWEEN ? AND ? ORDER BY f.day
    """, (first.isoformat(), last.isoformat()))
    if "stale" in snapshot:
        raise HealthError(snapshot["stale"])
    indexed = {row["day"]: row for row in snapshot["rows"]}
    days, logged = [], []
    elapsed = 0
    for i in range((last - first).days + 1):
        day = first + timedelta(days=i)
        key = day.isoformat()
        row = indexed.get(key)
        if day > today:
            state = "future"
        elif tracking_start and day < tracking_start:
            state = "beforeTracking"
        else:
            elapsed += 1
            state = "logged" if row else "unlogged"
        totals = {k: row[c] for k, c in FOOD_COLUMNS.items() if row[c] is not None} if state == "logged" else None
        if totals:
            logged.append(totals)
        days.append({"day": key, "state": state, "totals": totals, "entryIds": sorted(json.loads(row["ids"])) if totals else []})
    sums = total(logged) if logged else {}
    coverage = {k: sum(k in row for row in logged) for k in sums}
    return {"firstDay": first.isoformat(), "lastDay": last.isoformat(), "asOf": today.isoformat(),
            "daysElapsed": elapsed, "daysLogged": len(logged), "totals": sums or None,
            "dailyAverage": {k: round(v / coverage[k], 1) for k, v in sums.items()} or None,
            "daysReported": coverage, "days": days, "unreadableLines": snapshot.get("unreadableLines", 0)}


def parse_day(value: str | None, zone: ZoneInfo, now: datetime) -> str:
    if value in (None, "today"):
        return now.astimezone(zone).date().isoformat()
    if value == "yesterday":
        return (now.astimezone(zone).date() - timedelta(days=1)).isoformat()
    try:
        return date.fromisoformat(value).isoformat()
    except ValueError as error:
        raise HealthError("a day is YYYY-MM-DD, today, or yesterday") from error


def main(argv: list[str] | None = None, stdin=sys.stdin, stdout=sys.stdout, now: datetime | None = None) -> int:
    parser = argparse.ArgumentParser(description="The owner's health event log.")
    parser.add_argument("--tz", default=os.environ.get("HUMANWARE_TIME_ZONE") or os.environ.get("TZ"),
                        help="IANA time zone that decides which day an event belongs to")
    commands = parser.add_subparsers(dest="command", required=True)
    private = {"action": "store_true", "help": "also read private entries and the private domain"}
    commands.add_parser("add", help="log an event read as JSON from standard input; a repeated source and externalId is a no-op")
    revise = commands.add_parser("revise", help="restate fields of an entry with JSON from standard input")
    revise.add_argument("id")
    revise.add_argument("--source", help="only revise an entry this source wrote; any other id is refused as missing")
    commands.add_parser("remove", help="remove an entry").add_argument("id")
    day = commands.add_parser("day", help="a day's entries and what they add up to")
    day.add_argument("day", nargs="?")
    day.add_argument("--include-private", **private)
    span = commands.add_parser("range", help="the summary of each day from one day through another")
    span.add_argument("first")
    span.add_argument("last")
    span.add_argument("--include-private", **private)
    query = commands.add_parser("query", help="standing entries, read from the event files")
    query.add_argument("--domain", choices=DOMAINS)
    query.add_argument("--type")
    query.add_argument("--source")
    query.add_argument("--from", dest="first")
    query.add_argument("--to", dest="last")
    query.add_argument("--limit", type=int, default=200)
    query.add_argument("--include-private", **private)
    period = commands.add_parser("food-period", help="indexed meal totals and coverage for a local calendar period")
    period.add_argument("period", choices=("day", "week", "month", "quarter", "year"))
    period.add_argument("anchor", nargs="?", default="today")
    period.add_argument("--tracking-start", help="exclude earlier days from official statistics")
    commands.add_parser("rebuild", help="rebuild the SQLite view from the event files")
    commands.add_parser("sql", help="run one SELECT against the SQLite view").add_argument("statement")
    commands.add_parser("migrate-meals", help="one time: replay the old meal log into this log")
    args = parser.parse_args(argv)
    try:
        zone = None
        if args.tz:
            try:
                zone = ZoneInfo(args.tz)
            except Exception as error:
                raise HealthError(f"unknown time zone {args.tz}") from error

        def need_zone() -> ZoneInfo:
            if not zone:
                raise HealthError("name the time zone with --tz or HUMANWARE_TIME_ZONE")
            return zone

        root = data_root()
        moment = (now or datetime.now(zone or ZoneInfo("UTC"))).astimezone(zone or ZoneInfo("UTC"))
        unreadable = 0
        if args.command in ("add", "revise", "remove"):
            try:
                raw = json.load(stdin) if args.command != "remove" else None
            except json.JSONDecodeError as error:
                raise HealthError(f"standard input is not JSON: {error}") from error
            with Log(root, need_zone(), moment) as log:
                unreadable = log.unreadable
                try:
                    record = log.add(raw) if args.command == "add" else log.revise(args.id, raw, args.source) if args.command == "revise" else log.remove(args.id)
                    result = {"status": {"add": "created", "revise": "revised", "remove": "removed"}[args.command], "entry": record}
                except Duplicate as duplicate:
                    if args.command != "add":
                        raise
                    result = {"status": "exists", "entry": duplicate.existing}
                except Unchanged as unchanged:
                    if args.command != "revise":
                        raise
                    result = {"status": "exists", "entry": unchanged.existing}
        elif args.command == "day":
            entries, unreadable = standing(root, args.include_private)
            result = day_summary(entries, parse_day(args.day, need_zone(), moment))
            # A day holds a row for each of a hundred measurements Apple Health keeps; `domains` counts them and `query --domain metric` lists them.
            result["entries"] = [e for e in entries if e["day"] == result["day"] and e["domain"] != "metric"]
        elif args.command == "range":
            first, last = date.fromisoformat(parse_day(args.first, need_zone(), moment)), date.fromisoformat(parse_day(args.last, need_zone(), moment))
            if last < first or (last - first).days > 366:
                raise HealthError("a range runs forward and covers at most a year")
            entries, unreadable = standing(root, args.include_private)
            result = {"days": [day_summary(entries, (first + timedelta(days=n)).isoformat()) for n in range((last - first).days + 1)]}
        elif args.command == "query":
            entries, unreadable = standing(root, args.include_private)
            rows = [e for e in entries if (not args.domain or e["domain"] == args.domain) and (not args.type or e["type"] == args.type)
                    and (not args.source or e["source"] == args.source) and (not args.first or e["day"] >= args.first)
                    and (not args.last or e["day"] <= args.last)]
            result = {"count": len(rows), "entries": rows[-args.limit:] if args.limit > 0 else rows}
        elif args.command == "food-period":
            anchor = date.fromisoformat(parse_day(args.anchor, need_zone(), moment))
            start = date.fromisoformat(parse_day(args.tracking_start, zone, moment)) if args.tracking_start else None
            result = food_period(root, *calendar_bounds(args.period, anchor), moment.astimezone(zone).date(), start)
        elif args.command == "rebuild":
            result = rebuild(root)
        elif args.command == "sql":
            result = sql(root, args.statement)
        else:
            result = migrate_meals(root, need_zone(), moment)
        if unreadable:
            # Said every time, so a damaged log is never mistaken for a quiet day.
            result["unreadableLines"] = unreadable
    except HealthError as error:
        print(f"health: {error}", file=sys.stderr)
        return 2
    except OSError as error:
        print(f"health: the log could not be read or written: {error}", file=sys.stderr)
        return 1
    json.dump(result, stdout, ensure_ascii=False, indent=2)
    stdout.write("\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
