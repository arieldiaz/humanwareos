#!/usr/bin/env python3
"""The dashboard's data: private summary and history feeds.

Reads the health event log through ../health (its arithmetic, never a second copy), the
owner's targets, and optionally the weekly review files. Writes
generated/dashboard/current.json, which is rebuildable and never an authority.
No model, no network. Standard library only. README.md beside this file has the contract.
"""
from __future__ import annotations

import argparse
from datetime import date, datetime, timedelta
import json
import os
from pathlib import Path
import re
import statistics
import sys
import tempfile
from zoneinfo import ZoneInfo

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "health"))
import health  # noqa: E402

SCHEMA_VERSION = 1
DAYS = 35  # five weeks back from the end of the current week
MACROS = health.REQUIRED_NUTRIENTS
# Energy per gram, the general (Atwater) factors. A stack of these is how the page splits a day's calories by
# macro; it can differ a little from the logged kcal, which comes from labels and estimates.
KCAL_PER_GRAM = {"proteinG": 4, "carbsG": 4, "fatG": 9, "alcoholG": 7}
# The integrations Settings lists. Apple Health is the connection; these are the apps and devices known to write
# through it, found in an entry's `via` (the writer Apple Health names) or, for one with an importer of its own,
# in the entry's source. The last field is what each is for, shown until its data arrives. Any other writer
# found in the log gets a row of its own, so nothing that feeds the numbers is hidden.
APPLE_HEALTH = "apple_health"
INTEGRATIONS = (("oura", "Oura", ("oura",), ("sleep",)), ("apple_watch", "Apple Watch", ("watch",), ("workouts",)),
                ("withings", "Withings", ("withings", "health mate"), ("weight",)), ("omron", "OMRON", ("omron",), ("blood pressure",)))
SUPPLIES = {"sleep": "sleep", "readiness": "readiness", "activity": "calories burned and steps", "heart": "heart rate",
            "workout": "workouts", "weight": "weight", "body_measurement": "body composition", "blood_pressure": "blood pressure",
            "metric": "other measurements"}
# Resting energy is recorded only while a watch is worn. A day whose resting energy is under this share of the
# owner's typical day is a day the watch came off, and takes the typical figure.
RESTING_COMPLETE = 0.9
# A writer outside the known list is an integration only while it still writes: an app or a phone from years ago,
# found in imported history, is not one.
RECENT_DAYS = 30
RESTING_DAYS = 28

class DashboardError(Exception):
    """A refusal with one line for whoever runs the job."""


def load_targets(path: Path | None) -> dict:
    """{"trackingStart": day, "targets": [{"from": day, "<nutrient>": number}, ...]}; a missing file is no targets."""
    if path is None or not path.is_file():
        return {"trackingStart": None, "targets": []}
    try:
        raw = json.loads(path.read_text())
        start = raw.get("trackingStart")
        if start is not None:
            date.fromisoformat(start)
        rows = []
        for row in raw.get("targets", []):
            date.fromisoformat(row["from"])
            unknown = set(row) - {"from", *health.NUTRIENTS}
            if unknown or any(not isinstance(row[k], (int, float)) or isinstance(row[k], bool) or row[k] <= 0 for k in row if k != "from"):
                raise ValueError(f"bad target row starting {row['from']}")
            rows.append(row)
    except (ValueError, KeyError, TypeError, AttributeError, json.JSONDecodeError) as error:
        raise DashboardError(f"targets file {path} is not readable: {error}") from error
    return {"trackingStart": start, "targets": sorted(rows, key=lambda row: row["from"])}


def targets_for(targets: list[dict], day: str) -> dict:
    """The newest row that had started by that day, without its date."""
    standing = [row for row in targets if row["from"] <= day]
    return {k: v for k, v in standing[-1].items() if k != "from"} if standing else {}


def week_id(day: date) -> str:
    iso = day.isocalendar()
    return f"{iso.year}-W{iso.week:02d}"


def read_review(root: Path | None, week: str) -> dict | None:
    """Priorities and carried items from <root>/<week>/review.md: `## Priorities` bullets, and under
    `## Open items carried forward` a plain line names a group and the bullets after it are its items."""
    path = root / week / "review.md" if root else None
    if path is None or not path.is_file():
        return None
    sections: dict[str, list[str]] = {}
    name = None
    for line in path.read_text(errors="replace").splitlines():
        if line.startswith("## "):
            name = line[3:].strip()
            sections[name] = []
        elif name:
            sections[name].append(line.rstrip())
    priorities = [line[2:].strip() for line in sections.get("Priorities", []) if line.startswith("- ")]
    groups: list[dict] = []
    for line in sections.get("Open items carried forward", []):
        if line.startswith("- "):
            if not groups:
                groups.append({"group": "", "items": []})
            groups[-1]["items"].append(line[2:].strip())
        elif line and not line.endswith(".") and len(line) <= 40:
            groups.append({"group": line.strip(), "items": []})
    return {"week": week, "priorities": [p for p in priorities if not (p.startswith("(") and p.endswith(")"))],
            "carried": [g for g in groups if g["items"]]}


def energy(totals: dict) -> dict:
    """Calories each macro supplies, from its grams: {"proteinG": kcal, ...}. Alcohol only when there is some."""
    return {key: round(totals[key] * factor, 1) for key, factor in KCAL_PER_GRAM.items()
            if key in totals and (totals[key] or key != "alcoholG")}


def typical_resting(entries: list[dict], today: str) -> float | None:
    """The median resting energy of the four weeks before today, or None with under three days to go on."""
    first = (date.fromisoformat(today) - timedelta(days=RESTING_DAYS)).isoformat()
    values = [e["payload"]["restingCalories"] for e in entries
              if e["domain"] == "activity" and first <= e["day"] < today and e["payload"].get("restingCalories")]
    return round(statistics.median(values), 1) if len(values) >= 3 else None


def burned(activity: list[dict], resting: float | None) -> dict | None:
    """What a day burned: active energy as measured, plus resting energy.

    A total the source gave whole stands. Where resting energy is recorded by the hour (Apple Health), a day
    still under way or one the watch came off has too little of it, so the owner's typical resting day stands
    in and the figure is marked estimated. With no typical day to go on, only a whole measured total is shown.
    """
    day = next((p for p in reversed(activity) if "totalCalories" in p or "activeCalories" in p), None)
    if day is None:
        return None
    active, total, estimated = day.get("activeCalories"), day.get("totalCalories"), False
    hourly = "restingCalories" in day or total is None
    if resting and active is not None and hourly and day.get("restingCalories", 0) < RESTING_COMPLETE * resting:
        total, estimated = round(active + resting, 1), True
    return {"totalCalories": total, "activeCalories": active, "steps": day.get("steps"), "estimated": estimated}


def day_row(entries: list[dict], day: str, today: str, tracking_start: str | None, targets: list[dict],
            resting: float | None = None) -> dict:
    summary = health.day_summary(entries, day)
    burn = burned([e["payload"] for e in entries if e["domain"] == "activity"], resting)
    sleep = summary["sleep"]
    weights = summary["weight"]
    workouts = [{"type": e["payload"].get("activity") or e["type"], "durationSeconds": e["payload"].get("durationSeconds"),
                 "calories": e["payload"].get("calories"), "distanceMeters": e["payload"].get("distanceMeters"),
                 "startedAt": e["occurredAt"], "source": e["source"]} for e in entries if e["domain"] == "workout"]
    return {"day": day, "future": day > today, "official": bool(tracking_start) and day >= tracking_start,
            "food": {"count": summary["food"]["count"], "totals": summary["food"]["totals"],
                     "energy": energy(summary["food"]["totals"])},
            "targets": targets_for(targets, day), "targetEnergy": energy(targets_for(targets, day)), "burn": burn,
            "sleep": {"totalSleepSeconds": sleep["totalSleepSeconds"], "score": sleep["score"]} if sleep else None,
            "weightKg": weights[-1]["weightKg"] if weights else None, "workouts": workouts}


def week_row(days: list[dict], today: str) -> dict:
    """Sums over the days that have a food log; an unlogged day is unknown, not zero."""
    elapsed = [d for d in days if not d["future"]]
    logged = [d for d in elapsed if d["food"]["count"]]
    totals = {k: round(sum(d["food"]["totals"].get(k, 0) for d in logged), 1) for k in MACROS}
    target = {}
    for key in sorted({k for d in days for k in d["targets"]}):
        target[key] = round(sum(d["targets"].get(key, 0) for d in days), 1)
    workouts = [w for d in elapsed for w in d["workouts"]]
    nights = [d["sleep"]["totalSleepSeconds"] for d in elapsed if d["sleep"] and d["sleep"]["totalSleepSeconds"]]
    burned = [d["burn"]["totalCalories"] for d in elapsed if d["burn"] and d["burn"].get("totalCalories")]
    first = date.fromisoformat(days[0]["day"])
    return {"id": week_id(first), "number": first.isocalendar().week, "firstDay": days[0]["day"], "lastDay": days[-1]["day"],
            "current": days[0]["day"] <= today <= days[-1]["day"], "daysElapsed": len(elapsed), "daysLogged": len(logged),
            "totals": totals, "targets": target,
            "workouts": {"count": len(workouts), "durationSeconds": sum(w["durationSeconds"] or 0 for w in workouts)},
            "sleepAverageSeconds": round(sum(nights) / len(nights)) if nights else None,
            "burnAverageCalories": round(sum(burned) / len(burned)) if burned else None}


def meal_row(entry: dict, zone: ZoneInfo) -> dict:
    payload = entry["payload"]
    return {"id": entry["id"], "at": datetime.fromisoformat(entry["occurredAt"]).astimezone(zone).isoformat(timespec="minutes"),
            "kind": entry["type"], "title": payload.get("title") or entry["type"], "totals": health.entry_totals(entry),
            "energy": energy(health.entry_totals(entry)),
            "items": payload["items"], "confidence": payload.get("confidence"), "assumptions": payload.get("assumptions")}


def explore_row(entry: dict, zone: ZoneInfo) -> dict:
    """Standing food facts only. No notes, capture references, thread, or arbitrary payload fields."""
    meal = meal_row(entry, zone)
    fields = ("name", "amount", *health.NUTRIENTS)
    return {"day": entry["day"], "source": entry["source"], "updated": entry["recordedAt"],
            **{k: meal[k] for k in ("id", "at", "kind", "title", "confidence", "totals")},
            "items": [{k: item[k] for k in fields if k in item} for item in meal["items"]]}


def integration_rows(entries: list[dict], root: Path, today: str) -> list[dict]:
    """One row for each integration: Apple Health, the apps and devices known to write through it, and any other that
    wrote in the last thirty days.

    Apple Health is `connected` once its importer has run, and `lastAt` is that run. The others are `live` when
    the log holds data from them, with the latest of it and what they supply, else `no_data` with what they are for.
    `through` names Apple Health when that is how the data arrived.
    """
    def known(name: str) -> str | None:
        return next((key for key, _, words, _ in INTEGRATIONS if any(word in name.lower() for word in words)), None)

    seen: dict[str, dict] = {}
    for entry in entries:
        direct = known(entry["source"])
        if entry["source"] != APPLE_HEALTH and not direct:
            continue  # logged by hand or by an agent: not an integration
        via = entry["payload"].get("via") if entry["source"] == APPLE_HEALTH else None
        key = direct or (known(via) if via else None) or (via if via and via != "Apple Health" else APPLE_HEALTH)
        row = seen.setdefault(key, {"lastAt": entry["occurredAt"], "domains": [], "through": None})
        row["lastAt"] = max(row["lastAt"], entry["occurredAt"])
        row["through"] = row["through"] or ("Apple Health" if entry["source"] == APPLE_HEALTH and key != APPLE_HEALTH else None)
        if entry["domain"] not in row["domains"]:
            row["domains"].append(entry["domain"])

    def supplies(key: str) -> list[str]:
        return [SUPPLIES[d] for d in SUPPLIES if d in seen.get(key, {}).get("domains", [])]

    state = root / "operations" / "state" / "health" / f"{APPLE_HEALTH}.json"
    try:
        synced = json.loads(state.read_text()).get("lastImportAt") if state.is_file() else None
    except (OSError, ValueError, AttributeError):
        synced = None
    rows = [{"id": APPLE_HEALTH, "name": "Apple Health", "state": "connected" if state.is_file() else "not_connected",
             "lastAt": synced, "supplies": supplies(APPLE_HEALTH), "through": None}]
    for key, name, _, expects in INTEGRATIONS:
        found = seen.get(key)
        rows.append({"id": key, "name": name, "state": "live" if found else "no_data", "lastAt": found["lastAt"] if found else None,
                     "supplies": supplies(key) if found else list(expects), "through": found["through"] if found else "Apple Health"})
    listed = {APPLE_HEALTH, *(key for key, *_ in INTEGRATIONS)}
    recent = (date.fromisoformat(today) - timedelta(days=RECENT_DAYS)).isoformat()
    for key in sorted(k for k in seen if k not in listed and seen[k]["lastAt"][:10] >= recent):
        rows.append({"id": re.sub(r"[^a-z0-9]+", "_", key.lower()).strip("_") or "other", "name": key, "state": "live",
                     "lastAt": seen[key]["lastAt"], "supplies": supplies(key), "through": seen[key]["through"]})
    return rows


def build(root: Path, zone: ZoneInfo, now: datetime, targets_path: Path | None = None, reviews_root: Path | None = None) -> dict:
    config = load_targets(targets_path)
    entries, unreadable = health.standing(root)
    today_date = now.astimezone(zone).date()
    today = today_date.isoformat()
    sunday = today_date + timedelta(days=6 - today_date.weekday())
    first = sunday - timedelta(days=DAYS - 1)
    by_day: dict[str, list[dict]] = {}
    for entry in entries:
        by_day.setdefault(entry["day"], []).append(entry)
    resting = typical_resting(entries, today)
    days = [day_row(by_day.get(d, []), d, today, config["trackingStart"], config["targets"], resting)
            for d in ((first + timedelta(days=i)).isoformat() for i in range(DAYS))]
    weeks = [week_row(days[i:i + 7], today) for i in range(0, DAYS, 7)]
    meals = [meal_row(e, zone) for e in by_day.get(today, []) if e["domain"] == "food"]
    running = {k: 0.0 for k in MACROS}
    timeline = []
    for meal in meals:
        running = {k: round(running[k] + meal["totals"].get(k, 0), 1) for k in MACROS}
        timeline.append({"at": meal["at"], **running})
    return {"schemaVersion": SCHEMA_VERSION, "generatedAt": now.astimezone(zone).isoformat(timespec="seconds"),
            "timeZone": str(zone), "today": today, "trackingStart": config["trackingStart"],
            "targets": targets_for(config["targets"], today), "days": days, "weeks": weeks,
            "history": history(entries, zone),
            "mealHistory": [explore_row(e, zone) for e in entries if e["domain"] == "food"],
            "meals": meals, "timeline": timeline, "review": read_review(reviews_root, week_id(today_date)),
            "integrations": integration_rows(entries, root, today), "unreadableLines": unreadable}


def history(entries: list[dict], zone: ZoneInfo) -> dict:
    """Standing measurements only; no notes, external IDs or arbitrary payload fields."""
    workouts, readings = [], []
    extra = {"activity": ("restingCalories",), "sleep": ("bedtimeStart", "bedtimeEnd"),
             "metric": ("unit", "sum", "min", "max", "avg", "last", "count", "seconds", "value",
                        "averageHeartRate", "classification", "symptomsStatus")}
    for entry in entries:
        domain, payload = entry["domain"], entry["payload"]
        if domain not in health.NUMBERS and domain not in extra:
            continue
        row = {"day": entry["day"], "at": datetime.fromisoformat(entry["occurredAt"]).astimezone(zone).isoformat(timespec="seconds"),
               "source": entry["source"], "via": payload.get("via") if isinstance(payload.get("via"), str) else None}
        if domain == "workout":
            row["sport"] = payload.get("activity") if isinstance(payload.get("activity"), str) else entry["type"]
            for key in (*health.NUMBERS[domain], "elapsedSeconds", "averageBpm"):
                if isinstance(payload.get(key), (int, float)):
                    row[key] = payload[key]
            track = payload.get("track")
            if isinstance(track, list) and len(track) > 1 and all(
                    isinstance(point, list) and len(point) in (2, 3) and all(type(n) in (float, int) for n in point)
                    for point in track):
                row["track"] = track
            rates = payload.get("heartRates")
            if isinstance(rates, list) and rates and all(
                    isinstance(pair, list) and len(pair) == 2 and all(type(n) in (float, int) for n in pair)
                    for pair in rates):
                row["heartRates"] = rates
            workouts.append(row)
        else:
            keys = (*health.NUMBERS.get(domain, {}), *extra.get(domain, ()))
            values = {k: payload[k] for k in keys if isinstance(payload.get(k), (float, int, str))}
            if values:
                name = payload.get("metric") if isinstance(payload.get("metric"), str) else domain
                readings.append({**row, "name": name, "values": values})
    return {"workouts": workouts, "readings": readings}


def write(root: Path, document: dict) -> Path:
    if "history" in document:
        metadata = {k: document[k] for k in ("schemaVersion", "generatedAt", "timeZone", "today", "unreadableLines")}
        metadata["appleHealthAt"] = next((r["lastAt"] for r in document["integrations"] if r["id"] == APPLE_HEALTH), None)
        write_feed(root, "history.json", {**metadata, **document["history"]})
    return write_feed(root, "current.json", {k: v for k, v in document.items() if k != "history"})


def write_feed(root: Path, name: str, document: dict) -> Path:
    target = root / "generated" / "dashboard" / name
    target.parent.mkdir(parents=True, exist_ok=True)
    handle, temporary = tempfile.mkstemp(dir=target.parent, prefix=".current-", suffix=".json")
    with os.fdopen(handle, "w") as stream:
        json.dump(document, stream, separators=(",", ":"))
        stream.write("\n")
    os.chmod(temporary, 0o600)
    os.replace(temporary, target)
    return target


def main(argv: list[str] | None = None, stdout=sys.stdout, now: datetime | None = None) -> int:
    parser = argparse.ArgumentParser(description="Build the dashboard's data file from the health log.")
    parser.add_argument("--tz", default=os.environ.get("HUMANWARE_TIME_ZONE"))
    parser.add_argument("--targets", type=Path, default=os.environ.get("HUMANWARE_DASHBOARD_TARGETS") or None)
    parser.add_argument("--weekly-reviews", type=Path, default=os.environ.get("HUMANWARE_DASHBOARD_WEEKLY_REVIEWS") or None)
    parser.add_argument("command", choices=("build", "print"))
    args = parser.parse_args(argv)
    try:
        if not args.tz:
            raise DashboardError("a time zone is required: pass --tz or set HUMANWARE_TIME_ZONE")
        root = health.data_root()
        document = build(root, ZoneInfo(args.tz), now or datetime.now(ZoneInfo(args.tz)),
                         Path(args.targets) if args.targets else None, Path(args.weekly_reviews) if args.weekly_reviews else None)
    except (DashboardError, health.HealthError) as error:
        print(f"dashboard: {error}", file=sys.stderr)
        return 2
    if args.command == "print":
        json.dump(document, stdout, indent=1)
        stdout.write("\n")
        return 0
    path = write(root, document)
    json.dump({"written": str(path), "today": document["today"], "meals": len(document["meals"]),
               "unreadableLines": document["unreadableLines"]}, stdout)
    stdout.write("\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
