#!/usr/bin/env python3
"""Journal: gather a day's or a week's inputs for the agent, file the entry it writes, and stage it as a page.

docs/capture-funnel.md owns the rules. `gather` is deterministic: it reads the owner's voice
captures, the owner's own turns and the delivered replies in that day's conversations, and what the
photo library holds for the day, and prints one JSON bundle. `week` bundles the daily entries of one
ISO week, and nothing else. The agent writes the entry from the bundle. `write` files that entry
under generated/journal/ with a provenance header built from the bundle, never from the model, so
every entry names exactly the inputs it was written from. `stage` renders a filed entry as a page
the artifact service can promote.

  journal.py gather --date YYYY-MM-DD [--photos FILE] [--meals FILE] > bundle.json
  journal.py week --date YYYY-MM-DD > bundle.json          (the ISO week holding that date)
  journal.py write --bundle bundle.json --model NAME < entry.md
  journal.py stage --entry FILE --out DIR [--project ID]

Environment, supplied by the instance: HUMANWARE_DATA_ROOT, HUMANWARE_TZ (IANA zone that defines a
day), and optionally HUMANWARE_VOICE_CAPTURES_DB (the voice-intake capture store).
"""
import argparse
import datetime as dt
import hashlib
import html
import json
import os
import pathlib
import re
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
    rows = [dict(row) for row in connection.execute("select * from voice_captures order by captured_at")]
    connection.close()
    spoken, other = [], []
    for row in rows:
        captured = parse_time(row["captured_at"])
        if not captured or not start <= captured < end:
            continue
        text, clipped = clip(row["transcript"])
        item = {"at": captured.astimezone(zoneinfo.ZoneInfo(zone)).isoformat(timespec="minutes"), "device": row["device_name"],
                "place": row["location_label"], "title": row["summary"], "text": text, "clipped": clipped, "session": row["session_key"]}
        if row["kind"] in ("audio", "dictation"):
            if text:
                spoken.append({"id": f"voice:{row['id']}", **item})
        else:  # a photo, file, link or typed note; a photo may carry no words at all
            other.append({"id": f"capture:{row['id']}", "kind": row["kind"], "mark": row.get("context"), **item})
    return spoken, other


def connect_app(folder):
    """The outside app that held a conversation an app wrote into the data plane, or None for any other session."""
    try:
        record = json.loads((folder / "session.json").read_text())
    except (OSError, ValueError):
        return None
    return record.get("source") if isinstance(record, dict) and record.get("origin") == "connect" else None


def conversations(data_root, start, end, zone):
    """Owner turns, turns an app reported, and delivered replies from that day, per conversation, from the session records."""
    local = zoneinfo.ZoneInfo(zone)
    months = {(moment.year, moment.month) for moment in (start.astimezone(dt.timezone.utc), end.astimezone(dt.timezone.utc))}
    months |= {((year, month - 1) if month > 1 else (year - 1, 12)) for year, month in set(months)}  # a long thread is filed under its start month
    found = []
    for year, month in sorted(months):
        for folder in sorted((pathlib.Path(data_root) / "evidence" / "sessions" / f"{year:04d}" / f"{month:02d}").glob("*")):
            app = connect_app(folder)
            transcript = folder / "transcript.jsonl"
            if not (folder.name.startswith("slack-") or app) or not transcript.exists():
                continue
            turns, pending_reply, heard = [], None, set()
            for line in transcript.read_text(errors="replace").splitlines():
                try:
                    message = json.loads(line)
                except ValueError:
                    continue
                moment = parse_time(message.get("ts"))
                if not moment or not start <= moment < end or message.get("role") not in ("user", "reportedUser", "assistant"):
                    continue
                text = (message.get("text") or "").strip()
                stamp = moment.astimezone(local).isoformat(timespec="minutes")
                if message["role"] == "reportedUser":  # what a key-holding app says the owner said, never the owner speaking
                    if pending_reply:
                        turns.append(pending_reply)
                    pending_reply = None
                    body, clipped = clip(text)
                    turns.append({"who": f"reported by {app or 'an app'}", "at": stamp, "text": body, "clipped": clipped})
                elif message["role"] == "user":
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
                    pending_reply = {"who": message.get("agent") or app or "agent", "at": stamp, "text": body, "clipped": clipped}
            if pending_reply:
                turns.append(pending_reply)
            if any(turn["who"] == "owner" or turn["who"].startswith("reported by ") for turn in turns):
                found.append({"id": f"session:{folder.name}", "record": str(folder.relative_to(data_root)), **({"app": app} if app else {}), "turns": turns})
    return found


def gather(day, data_root, zone, voice_db=None, photos_file=None, meals_file=None):
    start, end = day_window(day, zone)
    captured = voice_captures(voice_db, start, end, zone)
    bundle = {"schema": SCHEMA, "day": day, "zone": zone, "voice": captured[0] if captured else [],
              "captures": captured[1] if captured else [], "conversations": conversations(data_root, start, end, zone),
              "meals": None, "photos": None, "unavailable": []}
    if captured is None:
        bundle["unavailable"].append("voice captures: store not configured or missing")
    if meals_file:
        bundle["meals"] = json.loads(pathlib.Path(meals_file).read_text())
        logged = {entry.get("captureId") for entry in bundle["meals"].get("entries", [])}
        for item in bundle["captures"]:  # a meal photo and its log entry are one meal, not two
            item["loggedAsMeal"] = item["id"].split(":", 1)[1] in logged
    else:
        bundle["unavailable"].append("meals: no meal log supplied")
    if photos_file:
        bundle["photos"] = json.loads(pathlib.Path(photos_file).read_text())
    else:
        bundle["unavailable"].append("photos: no library listing supplied")
    return bundle


def split_entry(text):
    """A filed entry is a `---` header and a body; return (header fields, header text, body)."""
    _, header, body = text.split("---\n", 2)
    fields = dict(line.split(": ", 1) for line in header.splitlines() if ": " in line and not line.startswith(" "))
    return fields, header, body


def gather_week(day, data_root, zone):
    """The daily entries of the ISO week holding `day`, Monday to Sunday. A week is written from its days."""
    date = dt.date.fromisoformat(day)
    monday = date - dt.timedelta(days=date.weekday())
    year, number, _ = date.isocalendar()
    bundle = {"schema": SCHEMA, "week": f"{year}-W{number:02d}", "start": monday.isoformat(),
              "end": (monday + dt.timedelta(days=6)).isoformat(), "zone": zone, "days": [], "unavailable": []}
    for offset in range(7):
        each = (monday + dt.timedelta(days=offset)).isoformat()
        entry = pathlib.Path(data_root) / "generated" / "journal" / each[:4] / f"{each}.md"
        if entry.exists():
            _, header, body = split_entry(entry.read_text())
            bundle["days"].append({"id": f"journal:{each}", "day": each, "sources": len(re.findall(r"^  - \w", header.split("unavailable:")[0], re.M)),
                                   "text": body.strip()})
        else:
            bundle["unavailable"].append(f"{each}: no daily entry")
    return bundle


def sources(bundle):
    if "week" in bundle:
        return [item["id"] for item in bundle["days"]]
    listed = [item["id"] for key in ("voice", "captures", "conversations") for item in bundle.get(key) or []]
    if (bundle.get("meals") or {}).get("count"):
        listed.append(f"meals:{bundle['day']}:{bundle['meals']['count']}")
    if bundle.get("photos"):
        listed.append(f"photos:{bundle['day']}:{bundle['photos']['count']}")
    return listed


def write(bundle, body, model, data_root, now=None):
    """File the entry. An earlier entry for the day or week is kept beside it, numbered, never overwritten."""
    if not body.strip():
        raise ValueError("the entry is empty")
    span = "week" if "week" in bundle else "day"
    day = bundle[span]
    if not sources(bundle):
        raise ValueError(f"nothing was gathered for {day}; no entry is filed")
    folder = pathlib.Path(data_root) / "generated" / "journal" / day[:4]
    folder.mkdir(parents=True, exist_ok=True)
    target = folder / f"{day}.md"
    if target.exists():
        kept = 1
        while (folder / f"{day}.v{kept}.md").exists():
            kept += 1
        target.rename(folder / f"{day}.v{kept}.md")
    digest = hashlib.sha256(json.dumps(bundle, sort_keys=True).encode()).hexdigest()
    header = ["---", f"{span}: {day}", f"zone: {bundle['zone']}", f"schema: {SCHEMA}",
              f"created: {(now or dt.datetime.now(dt.timezone.utc)).isoformat(timespec='seconds')}", f"model: {model}",
              "privacy: tier-1-local", f"bundle_sha256: {digest}", "sources:"]
    header += [f"  - {source}" for source in sources(bundle)]
    header += ["unavailable:"] + ([f"  - {item}" for item in bundle["unavailable"]] or ["  []"]) + ["---", ""]
    target.write_text("\n".join(header) + body.strip() + "\n")
    target.chmod(0o600)
    return target


def inline(text):
    text = html.escape(text)
    text = re.sub(r"\*\*(.+?)\*\*", r"<strong>\1</strong>", text)
    return re.sub(r"`(.+?)`", r"<code>\1</code>", text)


def render(body):
    """The entry's Markdown subset: headings, bullets, paragraphs, bold and code."""
    out, listing = [], False
    for line in body.splitlines():
        if line.startswith("- "):
            out.append(("" if listing else "<ul>") + f"<li>{inline(line[2:])}</li>")
            listing = True
            continue
        if listing:
            out.append("</ul>")
            listing = False
        level = len(line) - len(line.lstrip("#"))
        if 1 <= level <= 3 and line[level:level + 1] == " ":
            out.append(f"<h{level}>{inline(line[level + 1:])}</h{level}>")
        elif line.strip():
            out.append(f"<p>{inline(line)}</p>")
    return "\n".join(out + (["</ul>"] if listing else []))


PAGE = """<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="color-scheme" content="light dark">
<meta name="artifact-title" content="{title}">
<meta name="artifact-project" content="{project}">
<meta name="artifact-created" content="{created}">
<meta name="artifact-updated" content="{created}">
<meta name="artifact-status" content="journal entry">
<meta name="artifact-model" content="{model}">
<meta name="artifact-visibility" content="private">
<title>{title}</title>
<link rel="stylesheet" href="/artifacts/artifact.css">
<style>
main{{max-width:760px;margin:auto;padding:28px 18px 72px}}
h1{{font-size:clamp(1.5rem,4vw,2rem);margin-bottom:14px}}
h2{{font-size:1.125rem;margin:30px 0 8px;padding-top:12px;border-top:1px solid var(--artifact-border)}}
h3{{font-size:1rem;margin:20px 0 6px}}
p,li{{font-size:1rem;max-width:68ch}}
p{{margin-bottom:10px}}
ul{{padding-left:1.2rem;margin:0 0 12px}}
li{{margin-bottom:6px}}
code{{font:500 .85em ui-monospace,SFMono-Regular,Menlo,monospace}}
.sources{{color:var(--artifact-muted);font-size:.8125rem;margin-top:36px;padding-top:12px;border-top:1px solid var(--artifact-border)}}
</style>
</head>
<body>
<main>
{body}
<p class="sources">{note}</p>
</main>
<script src="/artifacts/artifact-shell.js"></script>
</body>
</html>
"""


def stage(entry, out, project="journal"):
    """Render a filed entry as index.html in `out`; return the page title and the entry's day or week."""
    fields, header, body = split_entry(pathlib.Path(entry).read_text())
    key = fields.get("week") or fields["day"]
    heading = re.search(r"^# (.+)$", body, re.M)
    title = heading.group(1) if heading else key
    count = len(re.findall(r"^  - \w", header.split("unavailable:")[0], re.M))
    missing = re.findall(r"^  - (.+)$", header.split("unavailable:")[1], re.M)
    note = f"Written by {fields['model']} from {count} {'source' if count == 1 else 'sources'}, listed in the entry's file."
    if missing:
        note += " Not available when written: " + "; ".join(missing) + "."
    out = pathlib.Path(out)
    out.mkdir(parents=True, exist_ok=True)
    (out / "index.html").write_text(PAGE.format(title=html.escape(title, quote=True), project=project, created=fields["created"][:10],
                                                model=html.escape(fields["model"], quote=True), body=render(body), note=html.escape(note)))
    return {"title": title, "key": key, "page": str(out / "index.html")}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    commands = parser.add_subparsers(dest="command", required=True)
    collect = commands.add_parser("gather")
    collect.add_argument("--date", required=True)
    collect.add_argument("--photos", help="JSON from `photos.py day <date>`")
    collect.add_argument("--meals", help="JSON from `meals.py day <date>`")
    weekly = commands.add_parser("week")
    weekly.add_argument("--date", required=True)
    file = commands.add_parser("write")
    file.add_argument("--bundle", required=True)
    file.add_argument("--model", required=True)
    page = commands.add_parser("stage")
    page.add_argument("--entry", required=True)
    page.add_argument("--out", required=True)
    page.add_argument("--project", default="journal")
    args = parser.parse_args(argv)
    if args.command == "stage":
        print(json.dumps(stage(args.entry, args.out, args.project)))
        return 0
    data_root, zone = os.environ.get("HUMANWARE_DATA_ROOT"), os.environ.get("HUMANWARE_TZ")
    if not data_root or not zone:
        print("journal: HUMANWARE_DATA_ROOT and HUMANWARE_TZ are required", file=sys.stderr)
        return 2
    if args.command == "gather":
        bundle = gather(args.date, data_root, zone, os.environ.get("HUMANWARE_VOICE_CAPTURES_DB"), args.photos, args.meals)
        print(json.dumps(bundle, indent=1, ensure_ascii=False))
        return 0
    if args.command == "week":
        print(json.dumps(gather_week(args.date, data_root, zone), indent=1, ensure_ascii=False))
        return 0
    try:
        print(write(json.loads(pathlib.Path(args.bundle).read_text()), sys.stdin.read(), args.model, data_root))
    except ValueError as error:
        print(f"journal: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
