#!/usr/bin/env python3
"""Daily journal: gather one local day's inputs for the agent, and file the entry it writes.

docs/capture-funnel.md owns the rules. `gather` is deterministic: it reads the owner's voice
captures, the owner's own turns and the delivered replies in that day's conversations, and what the
photo library holds for the day, and prints one JSON bundle. The agent writes the entry from the
bundle. `write` files that entry under generated/journal/ with a provenance header built from the
bundle, never from the model, so every entry names exactly the inputs it was written from.

  journal.py gather --date YYYY-MM-DD [--photos FILE] > bundle.json
  journal.py write --bundle bundle.json --model NAME < entry.md

Environment, supplied by the instance: HUMANWARE_DATA_ROOT, HUMANWARE_TZ (IANA zone that defines a
day), and optionally HUMANWARE_VOICE_CAPTURES_DB (the voice-intake capture store).
"""
import argparse
import datetime as dt
import hashlib
import json
import os
import pathlib
import sqlite3
import sys
import zoneinfo

SCHEMA = 1
TEXT_LIMIT = 6000
# A session transcript does not yet mark who authored a turn, so turns the system wrote in the
# owner's role are recognized by how they open. docs/capture-funnel.md lists this as an open item.
MACHINE_OPENINGS = ("[cron:", "<<<BEGIN_OPENCLAW", "[Subagent Context]", "[Inter-session message]", "[OpenClaw session event]",
                    "Begin this work now.", "Continue the OpenClaw runtime event.", "Exec completed", "Exec failed", "An async command",
                    "Authenticated owner email intake.", "<task-notification>", "<system-reminder>",
                    "OpenClaw runtime context", "System:")
VOICE_OPENING = "Owner voice capture."  # the words are in the capture store; the turn only anchors the reply
SILENT = {"NO_REPLY", ""}


def day_window(day, zone):
    start = dt.datetime.combine(dt.date.fromisoformat(day), dt.time.min, tzinfo=zoneinfo.ZoneInfo(zone))
    return start, start + dt.timedelta(days=1)


def parse_time(value):
    try:
        return dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    except (AttributeError, ValueError):
        return None


def clip(text):
    text = (text or "").strip()
    return (text[:TEXT_LIMIT] + " […]", True) if len(text) > TEXT_LIMIT else (text, False)


def voice_captures(database, start, end, zone):
    if not database or not pathlib.Path(database).exists():
        return None
    connection = sqlite3.connect(f"file:{database}?mode=ro", uri=True)
    connection.row_factory = sqlite3.Row
    rows = connection.execute("select id, kind, device_name, captured_at, location_label, summary, transcript, session_key "
                              "from voice_captures where transcript is not null order by captured_at").fetchall()
    connection.close()
    found = []
    for row in rows:
        captured = parse_time(row["captured_at"])
        if captured and start <= captured < end:
            text, clipped = clip(row["transcript"])
            found.append({"id": f"voice:{row['id']}", "at": captured.astimezone(zoneinfo.ZoneInfo(zone)).isoformat(timespec="minutes"),
                          "device": row["device_name"], "place": row["location_label"], "title": row["summary"],
                          "text": text, "clipped": clipped, "session": row["session_key"]})
    return found


def conversations(data_root, start, end, zone):
    """Owner turns and delivered replies from that day, per conversation, from the session records."""
    local = zoneinfo.ZoneInfo(zone)
    months = {(moment.year, moment.month) for moment in (start.astimezone(dt.timezone.utc), end.astimezone(dt.timezone.utc))}
    months |= {((year, month - 1) if month > 1 else (year - 1, 12)) for year, month in set(months)}  # a long thread is filed under its start month
    found = []
    for year, month in sorted(months):
        for folder in sorted((pathlib.Path(data_root) / "evidence" / "sessions" / f"{year:04d}" / f"{month:02d}").glob("slack-*")):
            transcript = folder / "transcript.jsonl"
            if not transcript.exists():
                continue
            turns, pending_reply, heard = [], None, set()
            for line in transcript.read_text(errors="replace").splitlines():
                try:
                    message = json.loads(line)
                except ValueError:
                    continue
                moment = parse_time(message.get("ts"))
                if not moment or not start <= moment < end or message.get("role") not in ("user", "assistant"):
                    continue
                text = (message.get("text") or "").strip()
                stamp = moment.astimezone(local).isoformat(timespec="minutes")
                if message["role"] == "user":
                    if (stamp, text) in heard:  # a thread with two agents records the owner's message once per agent
                        continue
                    heard.add((stamp, text))
                    if pending_reply:
                        turns.append(pending_reply)
                    pending_reply = None
                    if text.startswith(VOICE_OPENING):
                        turns.append({"who": "owner", "at": stamp, "text": "[voice capture; see the voice list]", "clipped": False})
                    elif text and not text.startswith(MACHINE_OPENINGS):
                        body, clipped = clip(text)
                        turns.append({"who": "owner", "at": stamp, "text": body, "clipped": clipped})
                elif text not in SILENT:  # keep only the last thing said before the owner next spoke
                    body, clipped = clip(text)
                    pending_reply = {"who": message.get("agent") or "agent", "at": stamp, "text": body, "clipped": clipped}
            if pending_reply:
                turns.append(pending_reply)
            if any(turn["who"] == "owner" for turn in turns):
                found.append({"id": f"session:{folder.name}", "record": str(folder.relative_to(data_root)), "turns": turns})
    return found


def gather(day, data_root, zone, voice_db=None, photos_file=None):
    start, end = day_window(day, zone)
    bundle = {"schema": SCHEMA, "day": day, "zone": zone, "voice": voice_captures(voice_db, start, end, zone),
              "conversations": conversations(data_root, start, end, zone), "photos": None, "unavailable": []}
    if bundle["voice"] is None:
        bundle["voice"] = []
        bundle["unavailable"].append("voice captures: store not configured or missing")
    if photos_file:
        bundle["photos"] = json.loads(pathlib.Path(photos_file).read_text())
    else:
        bundle["unavailable"].append("photos: no library listing supplied")
    return bundle


def sources(bundle):
    listed = [item["id"] for item in bundle["voice"]] + [item["id"] for item in bundle["conversations"]]
    if bundle.get("photos"):
        listed.append(f"photos:{bundle['day']}:{bundle['photos']['count']}")
    return listed


def write(bundle, body, model, data_root, now=None):
    """File the entry. An earlier entry for the day is kept beside it, numbered, never overwritten."""
    if not body.strip():
        raise ValueError("the entry is empty")
    day = bundle["day"]
    folder = pathlib.Path(data_root) / "generated" / "journal" / day[:4]
    folder.mkdir(parents=True, exist_ok=True)
    target = folder / f"{day}.md"
    if target.exists():
        kept = 1
        while (folder / f"{day}.v{kept}.md").exists():
            kept += 1
        target.rename(folder / f"{day}.v{kept}.md")
    digest = hashlib.sha256(json.dumps(bundle, sort_keys=True).encode()).hexdigest()
    header = ["---", f"day: {day}", f"zone: {bundle['zone']}", f"schema: {SCHEMA}",
              f"created: {(now or dt.datetime.now(dt.timezone.utc)).isoformat(timespec='seconds')}", f"model: {model}",
              "privacy: tier-1-local", f"bundle_sha256: {digest}", "sources:"]
    header += [f"  - {source}" for source in sources(bundle)] or ["  []"]
    header += ["unavailable:"] + ([f"  - {item}" for item in bundle["unavailable"]] or ["  []"]) + ["---", ""]
    target.write_text("\n".join(header) + body.strip() + "\n")
    target.chmod(0o600)
    return target


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    commands = parser.add_subparsers(dest="command", required=True)
    collect = commands.add_parser("gather")
    collect.add_argument("--date", required=True)
    collect.add_argument("--photos", help="JSON from `photos.py day <date>`")
    file = commands.add_parser("write")
    file.add_argument("--bundle", required=True)
    file.add_argument("--model", required=True)
    args = parser.parse_args(argv)
    data_root, zone = os.environ.get("HUMANWARE_DATA_ROOT"), os.environ.get("HUMANWARE_TZ")
    if not data_root or not zone:
        print("journal: HUMANWARE_DATA_ROOT and HUMANWARE_TZ are required", file=sys.stderr)
        return 2
    if args.command == "gather":
        bundle = gather(args.date, data_root, zone, os.environ.get("HUMANWARE_VOICE_CAPTURES_DB"), args.photos)
        print(json.dumps(bundle, indent=1, ensure_ascii=False))
        return 0
    try:
        print(write(json.loads(pathlib.Path(args.bundle).read_text()), sys.stdin.read(), args.model, data_root))
    except ValueError as error:
        print(f"journal: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
