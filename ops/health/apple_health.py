#!/usr/bin/env python3
"""Apple Health importer: what the owner's devices wrote to Apple Health, into the health log.

The iPhone app reads Apple Health (HealthKit) with one read permission and sends the last
two weeks of daily rows, and every reading of the types a person measures on purpose, as one JSON
document through the capture queue; capture intake hands the stored document to `import`. There is no provider API here and no credential of any kind. Apple
Health already holds what Oura, Withings, OMRON and the Apple Watch wrote, so this one
importer replaces three vendor integrations. All arithmetic is here, never in the app:
the app sends HealthKit's own values (a daily sum, a fraction, an interval) and this file
turns them into events. Every event is written with source `apple_health` and a stable
externalId, so a document sent again changes nothing and a changed day is restated.
Standard library only. IMPORTERS.md has the mapping and the document's shape.
"""
from __future__ import annotations

import argparse
from datetime import date, datetime, timedelta
import json
import math
import os
from pathlib import Path
import re
import sys
from zoneinfo import ZoneInfo

sys.dont_write_bytecode = True
import health  # noqa: E402
import oauth  # noqa: E402  (only its state directory and state writer; there is nothing to authorize)

SCHEMA = "humanware.apple-health/1"
SOURCE = "apple_health"
MAX_BYTES = 8 * 1024 * 1024
# Sleep samples this far apart are different sleeps; a night's wakings are inside one.
SLEEP_GAP = timedelta(hours=2)
ASLEEP = ("core", "deep", "rem", "asleep")
STAGES = ASLEEP + ("awake", "inBed")
METRIC_NAME = re.compile(r"^[A-Za-z0-9]{1,64}$")
FIELD_NAME = re.compile(r"^[A-Za-z][A-Za-z0-9]{0,31}$")
# The HealthKit identifiers (less their prefix) whose rows are written with privacy `private`: reproductive and
# sexual health, and mental health. They stay out of `day`, `range`, `query`, the index and the dashboard unless
# asked for. A test holds every name here to a type the app reads.
PRIVATE = frozenset((
    "BasalBodyTemperature", "BleedingAfterMenopause", "BleedingAfterPregnancy", "BleedingDuringPregnancy", "BreastPain",
    "CervicalMucusQuality", "Contraceptive", "HotFlashes", "InfrequentMenstrualCycles", "IntermenstrualBleeding",
    "IrregularMenstrualCycles", "Lactation", "MenopausalState", "MenstrualFlow", "OvulationTestResult", "PelvicPain",
    "PersistentIntermenstrualBleeding", "Pregnancy", "PregnancyTestResult", "ProgesteroneTestResult",
    "ProlongedMenstrualPeriods", "SexualActivity", "VaginalDryness", "StateOfMind", "GAD7Assessment", "PHQ9Assessment"))


class Unreadable(Exception):
    """A record that cannot become an event; it is skipped and counted."""


def moment(value, zone: ZoneInfo) -> datetime:
    try:
        parsed = datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
    except (AttributeError, ValueError) as error:
        raise Unreadable("not a time") from error
    return (parsed.replace(tzinfo=zone) if parsed.tzinfo is None else parsed).astimezone(zone)


def text(value, limit: int = 80) -> str:
    if not isinstance(value, str) or not value.strip():
        raise Unreadable("missing text")
    return " ".join(value.split())[:limit]


def num(value) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
        raise Unreadable("not a number")
    return float(value)


def event(domain: str, kind: str, occurred_at, day: str, external_id: str, payload: dict) -> dict:
    row = {"domain": domain, "type": kind, "occurredAt": occurred_at.isoformat(timespec="seconds"), "day": day,
           "source": SOURCE, "externalId": external_id, "payload": payload}
    if payload.get("metric") in PRIVATE:
        row["privacy"] = "private"
    return row


def identifier(value) -> str:
    key = text(value, 64)
    if not all(c.isalnum() or c in "-_" for c in key):
        raise Unreadable("odd id")
    return key


def activity_event(row: dict, zone: ZoneInfo) -> dict:
    """One event per local day. totalCalories is active plus resting, and only when both are known."""
    day = date.fromisoformat(row["day"]).isoformat()
    active, resting, steps = (None if row.get(k) is None else num(row[k]) for k in ("activeKcal", "restingKcal", "steps"))
    if active is None and steps is None:
        raise Unreadable("a day with neither active energy nor steps")
    payload = {"via": "Apple Health"}
    if active is not None:
        payload["activeCalories"] = round(active, 1)
    if resting is not None:
        payload["restingCalories"] = round(resting, 1)
    if active is not None and resting is not None:
        payload["totalCalories"] = round(active + resting, 1)
    if steps is not None:
        payload["steps"] = int(round(steps))
    return event("activity", "daily", datetime.fromisoformat(day).replace(tzinfo=zone), day, f"activity:{day}", payload)


def sample_event(domain: str, kind: str, prefix: str, row: dict, zone: ZoneInfo, fields: dict) -> dict:
    at = moment(row.get("at"), zone)
    payload = {**fields, "via": text(row.get("via"))}
    return event(domain, kind, at, at.date().isoformat(), f"{prefix}:{identifier(row.get('id'))}", payload)


def weight_event(row: dict, zone: ZoneInfo) -> dict:
    return sample_event("weight", "weigh_in", "weight", row, zone, {"weightKg": round(num(row["kg"]), 3)})


def body_fat_event(row: dict, zone: ZoneInfo) -> dict:
    # HealthKit holds a fraction; the log holds percent.
    return sample_event("body_measurement", "composition", "body_fat", row, zone, {"fatRatioPct": round(num(row["fraction"]) * 100, 2)})


def blood_pressure_event(row: dict, zone: ZoneInfo) -> dict:
    return sample_event("blood_pressure", "reading", "bp", row, zone,
                        {"systolic": num(row["systolic"]), "diastolic": num(row["diastolic"])})


def workout_event(row: dict, zone: ZoneInfo) -> dict:
    fields = {"activity": text(row.get("activity"), 40), "durationSeconds": int(round(num(row["durationSeconds"])))}
    if row.get("activeKcal") is not None:
        fields["calories"] = round(num(row["activeKcal"]), 1)
    if row.get("meters") is not None:
        fields["distanceMeters"] = round(num(row["meters"]), 1)
    if row.get("elapsedSeconds") is not None:
        elapsed = num(row["elapsedSeconds"])
        if not 0 <= elapsed <= 7 * health.DAY:
            raise Unreadable("invalid elapsed time")
        fields["elapsedSeconds"] = elapsed
    if row.get("averageBpm") is not None:
        bpm = num(row["averageBpm"])
        if not 0 < bpm <= 300:
            raise Unreadable("invalid average heart rate")
        fields["averageBpm"] = round(bpm, 1)
    rates = row.get("heartRates")
    if rates is not None:
        if not isinstance(rates, list) or not rates:
            raise Unreadable("invalid heart rate series")
        previous = 0
        for pair in rates:
            if not isinstance(pair, list) or len(pair) != 2:
                raise Unreadable("invalid heart rate sample")
            seconds, bpm = map(num, pair)
            if not previous <= seconds <= fields.get("elapsedSeconds", fields["durationSeconds"]) or not 0 < bpm <= 300:
                raise Unreadable("invalid heart rate values")
            previous = seconds
        fields["heartRates"] = rates
    if row.get("track") is not None:
        track = row["track"]
        if not isinstance(track, list) or not 2 <= len(track) <= 100000:
            raise Unreadable("invalid track")
        last_time = last_distance = 0
        for point in track:
            if not isinstance(point, list) or len(point) not in (2, 3):
                raise Unreadable("invalid track point")
            seconds, meters = map(num, point[:2])
            if not (last_time < seconds <= fields.get("elapsedSeconds", fields["durationSeconds"])
                    and last_distance <= meters <= 1_000_000 and (len(point) == 2 or 0 < num(point[2]) <= 300)):
                raise Unreadable("invalid track values")
            last_time, last_distance = seconds, meters
        fields["track"] = track
    return sample_event("workout", "session", "workout", row, zone, fields)


def metric_name(value) -> str:
    name = text(value, 64)
    if not METRIC_NAME.match(name):
        raise Unreadable("odd metric name")
    return name


def percent(unit: str) -> float:
    """HealthKit holds a percentage as a fraction of one; the log holds percent, as it does for body fat."""
    return 100.0 if unit == "%" else 1.0


def metric_day_event(row: dict, zone: ZoneInfo) -> dict:
    """One quantity type for one local day, from HealthKit's own statistics: `metric:daily`, `daily:<Type>:<day>`."""
    name, unit = metric_name(row.get("type")), text(row.get("unit"), 24)
    day = date.fromisoformat(row["day"]).isoformat()
    values = {key: round(num(row[key]) * percent(unit), 4) for key in ("sum", "min", "avg", "max", "last") if row.get(key) is not None}
    if not values:
        raise Unreadable("a day with no numbers")
    payload = {"metric": name, "unit": unit, **values, "via": "Apple Health"}
    return event("metric", "daily", datetime.fromisoformat(day).replace(tzinfo=zone), day, f"daily:{name}:{day}", payload)


def metric_sample_event(row: dict, zone: ZoneInfo) -> dict:
    """One reading of a type a person measures on purpose, with the app that wrote it: `metric:sample`, `sample:<Type>:<UUID>`."""
    name, unit = metric_name(row.get("type")), text(row.get("unit"), 24)
    return sample_event("metric", "sample", f"sample:{name}", row, zone, {"metric": name, "unit": unit, "value": round(num(row["value"]) * percent(unit), 4)})


def category_event(row: dict, zone: ZoneInfo) -> dict:
    """How many samples of one category value a local day held, and for how long: `metric:category`, `category:<Type>:<day>:<value>`."""
    name, day = metric_name(row.get("type")), date.fromisoformat(row["day"]).isoformat()
    value, count = num(row["value"]), num(row["count"])
    if value != int(value) or count != int(count) or count < 0:
        raise Unreadable("not whole numbers")
    payload = {"metric": name, "value": int(value), "count": int(count), "seconds": round(num(row["seconds"]), 1), "via": "Apple Health"}
    return event("metric", "category", datetime.fromisoformat(day).replace(tzinfo=zone), day, f"category:{name}:{day}:{int(value)}", payload)


def record_event(row: dict, zone: ZoneInfo) -> dict:
    """An electrocardiogram, a state of mind or a scored assessment as a few HealthKit numbers: `metric:record`, `record:<Type>:<UUID>`."""
    name, values = metric_name(row.get("type")), row.get("numbers")
    if not isinstance(values, dict) or not values or len(values) > 16:
        raise Unreadable("no numbers")
    fields = {}
    for key, value in values.items():
        if not FIELD_NAME.match(str(key)) or key in ("metric", "via"):
            raise Unreadable("odd field name")
        fields[key] = round(num(value), 4)
    return sample_event("metric", "record", f"record:{name}", row, zone, {"metric": name, **fields})


def union_seconds(spans: list) -> int:
    """Seconds covered by the intervals, counting an overlap once."""
    total, end = 0.0, None
    for start, stop in sorted(spans):
        if end is None or start > end:
            total += (stop - start).total_seconds()
            end = stop
        elif stop > end:
            total += (stop - end).total_seconds()
            end = stop
    return int(round(total))


def sleep_nights(rows: list, zone: ZoneInfo, skipped: list) -> dict:
    """The main sleep of each local day, by the app that wrote it.

    Each app's samples are grouped into sleeps (a gap over two hours starts another); the day
    is the one the sleep ended; the app with the most time asleep names the night. Apps are
    never added together, and a nap is not counted beside the night.
    """
    by_app: dict = {}
    for row in rows:
        try:
            start, end, stage = moment(row.get("start"), zone), moment(row.get("end"), zone), row.get("stage")
            if stage not in STAGES or end <= start:
                raise Unreadable("not a sleep interval")
            by_app.setdefault(text(row.get("via")), []).append((start, end, stage))
        except (Unreadable, AttributeError, TypeError) as error:
            skipped.append(f"sleep sample: unreadable record ({type(error).__name__ if not isinstance(error, Unreadable) else error})")
    best: dict = {}
    for app, samples in by_app.items():
        groups: list = []
        for sample in sorted(samples):
            if groups and sample[0] - groups[-1]["end"] <= SLEEP_GAP:
                groups[-1]["samples"].append(sample)
                groups[-1]["end"] = max(groups[-1]["end"], sample[1])
            else:
                groups.append({"samples": [sample], "end": sample[1]})
        for group in groups:
            seen = group["samples"]
            span = lambda *stages: [(s, e) for s, e, kind in seen if kind in stages]  # noqa: E731
            asleep = union_seconds(span(*ASLEEP))
            if not asleep:
                continue
            night = {"day": group["end"].date().isoformat(), "app": app, "start": min(s for s, _, _ in seen), "end": group["end"],
                     "asleep": asleep, "inBed": union_seconds([(s, e) for s, e, _ in seen])}
            if span("core", "deep", "rem"):
                night.update(deep=union_seconds(span("deep")), rem=union_seconds(span("rem")), light=union_seconds(span("core")))
            if span("awake"):
                night["awake"] = union_seconds(span("awake"))
            if (night["day"], app) not in best or night["asleep"] > best[(night["day"], app)]["asleep"]:
                best[(night["day"], app)] = night
    nights: dict = {}
    for night in best.values():
        held = nights.get(night["day"])
        if not held or (night["asleep"], night["app"]) > (held["asleep"], held["app"]):
            nights[night["day"]] = night
    return nights


def sleep_event(night: dict) -> dict:
    payload = {"sleepType": "long_sleep", "bedtimeStart": night["start"].isoformat(timespec="seconds"),
               "bedtimeEnd": night["end"].isoformat(timespec="seconds"), "totalSleepSeconds": night["asleep"],
               "timeInBedSeconds": night["inBed"], "via": night["app"]}
    for key, name in (("deep", "deepSleepSeconds"), ("rem", "remSleepSeconds"), ("light", "lightSleepSeconds"), ("awake", "awakeSeconds")):
        if key in night:
            payload[name] = night[key]
    return event("sleep", "period", night["start"], night["day"], f"sleep:{night['day']}", payload)


def read_document(path: Path) -> dict:
    try:
        if path.stat().st_size > MAX_BYTES:
            raise health.HealthError("the document is larger than it should be")
        document = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise health.HealthError(f"cannot read {path.name}: {type(error).__name__}") from error
    if not isinstance(document, dict) or document.get("schema") != SCHEMA:
        raise health.HealthError(f"not an Apple Health document ({SCHEMA})")
    return document


def events_from(document: dict, default_zone: ZoneInfo) -> tuple:
    """The events a document describes, and one line for each record that could not be read."""
    try:
        zone = ZoneInfo(document["timeZone"])
    except Exception:  # an unknown or absent zone: the instance's own
        zone = default_zone
    try:
        first_day = date.fromisoformat(document["fromDay"]).isoformat()
    except (KeyError, TypeError, ValueError):
        first_day = None
    events, skipped = [], []
    for name, build in (("days", activity_event), ("weights", weight_event), ("bodyFat", body_fat_event),
                        ("bloodPressure", blood_pressure_event), ("workouts", workout_event), ("metrics", metric_day_event),
                        ("samples", metric_sample_event), ("categories", category_event), ("records", record_event)):
        rows = document.get(name) or []
        for row in rows if isinstance(rows, list) else []:
            try:
                events.append(build(row, zone))
            except (Unreadable, KeyError, TypeError, ValueError, AttributeError) as error:
                skipped.append(f"{name}: unreadable record ({type(error).__name__ if not isinstance(error, Unreadable) else error})")
    rows = document.get("sleep") or []
    for day, night in sorted(sleep_nights(rows if isinstance(rows, list) else [], zone, skipped).items()):
        if first_day and day < first_day:
            continue  # the window cut this night short; the import that had all of it stands
        events.append(sleep_event(night))
    return events, skipped


def run(path: Path, root: Path, zone: ZoneInfo, now: datetime) -> dict:
    events, skipped = events_from(read_document(path), zone)
    counts = {"created": 0, "revised": 0, "unchanged": 0, "removed": 0}
    with health.Log(root, zone, now) as log:
        for item in events:
            try:
                if item["domain"] == "workout":
                    # Overlapping windows from an older phone must not erase richer samples.
                    old = log.key(SOURCE, item["externalId"])
                    if old and "heartRates" in old["payload"] and old["occurredAt"] == item["occurredAt"]:
                        item["payload"].setdefault("heartRates", old["payload"]["heartRates"])
                    if old and old["payload"].get("distanceMeters") == item["payload"].get("distanceMeters"):
                        for key in ("track", "elapsedSeconds", "averageBpm"):
                            if key in old["payload"]:
                                item["payload"].setdefault(key, old["payload"][key])
                counts[log.upsert(item)[1]] += 1
            except health.HealthError as error:
                skipped.append(f"{item['externalId']}: {error}")
    directory = oauth.state_dir(root)
    directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    # When it last ran and nothing about the owner: the dashboard reads this file's existence.
    oauth.save_state(directory / f"{SOURCE}.json", {"lastImportAt": now.isoformat(timespec="seconds")})
    result = {"provider": SOURCE, "read": len(events), **counts, "skipped": len(skipped)}
    if skipped:
        result["skippedFirst"] = skipped[:5]
    return result


def main(argv: list = None, stdout=sys.stdout, now: datetime = None) -> int:
    parser = argparse.ArgumentParser(description="Apple Health importer for the health event log.")
    parser.add_argument("--tz", default=os.environ.get("HUMANWARE_TIME_ZONE") or os.environ.get("TZ"),
                        help="IANA time zone, used when the document names none")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("import", help="write the events of one document the app sent").add_argument("file", type=Path)
    args = parser.parse_args(argv)
    try:
        if not args.tz:
            raise health.HealthError("name the time zone with --tz or HUMANWARE_TIME_ZONE")
        try:
            zone = ZoneInfo(args.tz)
        except Exception:
            raise health.HealthError(f"unknown time zone {args.tz}") from None
        result = run(args.file, health.data_root(), zone, (now or datetime.now(zone)).astimezone(zone))
    except health.HealthError as error:
        print(f"health: apple_health: {error}", file=sys.stderr)
        return 1
    except OSError as error:
        print(f"health: apple_health: {type(error).__name__}: {error}", file=sys.stderr)
        return 1
    json.dump(result, stdout)
    stdout.write("\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
