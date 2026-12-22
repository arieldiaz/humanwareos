#!/usr/bin/env python3
"""The dashboard's data: one JSON file the private dashboard page draws from.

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
# What each number on the page depends on, and which importers' sync state says one has ever run. Apple Health
# is every body source at once: what Oura, Withings and the Apple Watch write to it arrives through one importer.
SOURCES = (("food", "Meals", ("food",), ()), ("sleep", "Sleep", ("sleep",), ("oura", "apple_health")),
           ("burn", "Calories burned", ("activity",), ("oura", "apple_health")), ("workout", "Workouts", ("workout",), ("apple_health",)),
           ("weight", "Weight", ("weight",), ("withings", "apple_health")))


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


def day_row(entries: list[dict], day: str, today: str, tracking_start: str | None, targets: list[dict]) -> dict:
    summary = health.day_summary(entries, day)
    activity = [e["payload"] for e in entries if e["domain"] == "activity"]
    burn = next(({"totalCalories": p.get("totalCalories"), "activeCalories": p.get("activeCalories"), "steps": p.get("steps")}
                 for p in reversed(activity) if "totalCalories" in p or "activeCalories" in p), None)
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


def source_rows(entries: list[dict], root: Path) -> list[dict]:
    """A source is live when the log has data for it, whoever wrote it; waiting once any of its importers has run."""
    rows = []
    for key, label, domains, importers in SOURCES:
        mine = [e for e in entries if e["domain"] in domains]
        last = max((e["occurredAt"] for e in mine), default=None)
        ran = next((name for name in importers if (root / "operations" / "state" / "health" / f"{name}.json").is_file()), None)
        wrote = max(mine, key=lambda e: e["occurredAt"])["source"] if mine else None
        state = "live" if last else ("waiting" if ran else ("not_connected" if importers else "empty"))
        # The importer named is the one that supplied the data, else one that has run, else the one to connect first.
        importer = wrote if wrote in importers else ran or (importers[0] if importers else None)
        rows.append({"id": key, "label": label, "state": state, "lastAt": last, "importer": importer})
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
    days = [day_row(by_day.get(d, []), d, today, config["trackingStart"], config["targets"])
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
            "mealHistory": [explore_row(e, zone) for e in entries if e["domain"] == "food"],
            "meals": meals, "timeline": timeline, "review": read_review(reviews_root, week_id(today_date)),
            "sources": source_rows(entries, root), "unreadableLines": unreadable}


def write(root: Path, document: dict) -> Path:
    target = root / "generated" / "dashboard" / "current.json"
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
