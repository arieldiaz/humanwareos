"""Read-only OpenClaw 2026.11.2 stores and legacy 2026.7.1 files.

State root contains agents/. Canonical errors propagate; legacy fallback is
allowed only when canonical sessions are absent (including the known 7.1 auth schema). No migration or repair is performed.
"""
from __future__ import annotations
import base64
import json
import os
import re
import shutil
import subprocess
import sys
from contextlib import contextmanager
from pathlib import Path
import sqlite3


class SessionStoreError(ValueError):
    """Canonical state requires repair or is unsupported."""


def database_path(state_root, agent_id):
    if not agent_id or Path(agent_id).name != agent_id or agent_id in {".", ".."}:
        raise ValueError("agent_id must be one directory name")
    return Path(state_root) / "agents" / agent_id / "agent" / "openclaw-agent.sqlite"


def _present(path):
    try:
        path.stat()
    except FileNotFoundError:
        return False
    return True


def iter_agent_ids(state_root):
    agents = Path(state_root) / "agents"
    if not _present(agents):
        return
    for agent in sorted(agents.iterdir()):
        if agent.is_dir() and (_present(database_path(state_root, agent.name)) or _present(agent / "sessions" / "sessions.json")):
            yield agent.name


@contextmanager
def _database(path):
    # immutable=1 would miss live committed WAL records.
    connection = sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True, timeout=2)
    connection.row_factory = sqlite3.Row
    try:
        connection.execute("PRAGMA query_only = ON")
        connection.execute("BEGIN")
        yield connection
    finally:
        connection.close()



_LEGACY_TABLES = {
    "schema_meta", "cache_entries", "auth_profile_store", "auth_profile_state",
    "memory_index_meta", "memory_index_sources", "memory_index_chunks",
    "memory_embedding_cache", "memory_index_state",
}


def _canonical_sessions_present(path, agent_id):
    if not _present(path):
        return False
    try:
        with _database(path) as connection:
            tables = {row[0] for row in connection.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
            # 7.1 already owns this filename for auth/memory. Recognize only its exact
            # schema, never a partially migrated, unrelated or damaged session store.
            extensions = tables - _LEGACY_TABLES
            known_legacy_tables = _LEGACY_TABLES <= tables and all(re.match(r"^memory_index_chunks_(fts|vec)(_|$)", table) for table in extensions)
            if known_legacy_tables and connection.execute("PRAGMA user_version").fetchone()[0] == 1:
                row = connection.execute("SELECT role, schema_version, agent_id FROM schema_meta WHERE meta_key = 'primary'").fetchone()
                if row and tuple(row) == ("agent", 1, agent_id):
                    return False
            return True
    except sqlite3.OperationalError as error:
        # One agent store the gateway holds shut must not take every other agent's
        # sessions off the console; the next rebuild retries it.
        print(f"openclaw_sessions: skipping {path}: {error}", file=sys.stderr)
        return False


def _node_decode(expression, items, failure):
    """Run one Node expression over a JSON list; system Python lacks zstd and brotli, Node has both."""
    script = f'const z=require("zlib");process.stdout.write(JSON.stringify(JSON.parse(require("fs").readFileSync(0,"utf8")).map(b=>{expression})))'
    node = os.environ.get("NODE_BIN") or shutil.which("node") or "/opt/homebrew/opt/node/bin/node"
    try:
        result = subprocess.run([node, "-e", script], input=json.dumps(items), capture_output=True, text=True, check=True, timeout=60)
    except (OSError, subprocess.SubprocessError) as error:
        raise SessionStoreError(failure) from error
    return json.loads(result.stdout)


def zstd_decompress(blobs):
    """Decode OpenClaw's zstd transcript payloads."""
    if not blobs:
        return []
    if any(blob is None for blob in blobs):
        raise SessionStoreError("Canonical transcript event has no payload")
    return _node_decode('z.zstdDecompressSync(Buffer.from(b,"base64")).toString("utf8")',
                        [base64.b64encode(bytes(blob)).decode() for blob in blobs],
                        "Cannot decode compressed transcript payload")


def brotli_decompress(items):
    """Decode OpenClaw's brotli trajectory payloads; items are (blob, recorded UTF-8 size)."""
    if not items:
        return []
    if any(blob is None or not isinstance(size, int) for blob, size in items):
        raise SessionStoreError("Canonical trajectory event has no payload")
    # Same bound OpenClaw applies when it reads the row: output must match the recorded size.
    return _node_decode('(o=>{if(o.length!==b[1])throw new Error("size");return o.toString("utf8")})(z.brotliDecompressSync(Buffer.from(b[0],"base64"),{maxOutputLength:b[1]}))',
                        [[base64.b64encode(bytes(blob)).decode(), size] for blob, size in items],
                        "Cannot decode compressed trajectory payload")




def _object(raw, label):
    try:
        value = json.loads(raw)
    except (TypeError, json.JSONDecodeError) as error:
        raise SessionStoreError(f"Invalid canonical {label} JSON") from error
    if not isinstance(value, dict):
        raise SessionStoreError(f"Canonical {label} must be an object")
    return value


def _marker(path, agent_id, session_id):
    return f"sqlite:{agent_id}:{session_id}:{path.resolve()}"


_HISTORY_FIELDS = (
    "origin", "route", "deliveryContext", "groupId", "groupChannel", "lastThreadId",
    "lastChannel", "lastTo", "lastAccountId", "label", "displayName", "archivedAt",
)
_WINDOW_FIELDS = {
    "created_at": "createdAt", "updated_at": "updatedAt", "started_at": "startedAt",
    "ended_at": "endedAt", "status": "status", "chat_type": "chatType",
    "channel": "channel", "account_id": "accountId", "model_provider": "modelProvider",
    "model": "model", "agent_harness_id": "agentHarnessId",
    "parent_session_key": "parentSessionKey", "spawned_by": "spawnedBy", "display_name": "displayName",
}


_SLACK_SESSION_KEY = re.compile(
    r"^agent:[^:]+:slack:channel:([^:]+):thread:(\d+(?:\.\d+)?)$",
    re.IGNORECASE,
)


def session_key_fields(session_key):
    """Recover stable Slack identity from the canonical logical key."""
    match = _SLACK_SESSION_KEY.match(str(session_key or ""))
    if not match:
        return {}
    return {
        "channel": "slack",
        "lastChannel": "slack",
        "groupId": match.group(1).upper(),
        "lastThreadId": match.group(2),
    }


def logical_session_id(agent_id, session_key, entry):
    """The ledger's logical session: one Slack thread across windows and agents, else one window.

    `entry` is an iter_sessions entry, or `session_key_fields(key)` plus sessionId for a row without one.
    """
    origin = entry.get("origin") or {}
    channel_id = str(entry.get("groupId") or origin.get("nativeChannelId") or "").upper()
    thread_id = str(entry.get("lastThreadId") or ((entry.get("route") or {}).get("thread") or {}).get("id") or "")
    slack = (":slack:" in str(session_key or "") or "slack" in (entry.get("channel"), entry.get("lastChannel"))
             or "slack" in (origin.get("provider"), origin.get("surface")))
    return f"slack:{channel_id}:{thread_id}" if slack and channel_id and thread_id else f"openclaw:{agent_id}:{entry.get('sessionId')}"




def _window_fields(window):
    return {target: window[source] for source, target in _WINDOW_FIELDS.items() if window[source] is not None}


def iter_sessions(state_root, agent_id, *, include_history=False):
    """Yield (key, entry), preserving archives and current-entry fields.

    include_history adds distinct historical sessionIds under the same key; do
    not convert that iterator to a dict. Historical usage comes from transcripts,
    never inherited current counters. sessionFile uses upstream SQLite markers.
    """
    path = database_path(state_root, agent_id)
    if not _canonical_sessions_present(path, agent_id):
        registry = Path(state_root) / "agents" / agent_id / "sessions" / "sessions.json"
        if not _present(registry):
            return
        with registry.open(encoding="utf-8") as handle:
            entries = json.load(handle)
        if not isinstance(entries, dict):
            raise SessionStoreError("Legacy session registry must be an object")
        for key, entry in entries.items():
            if isinstance(entry, dict) and entry.get("sessionId"):
                yield key, entry
        return
    with _database(path) as connection:
        for row in connection.execute("SELECT session_key, current_session_id, entry_json, updated_at FROM session_nodes ORDER BY session_key"):
            entry = _object(row["entry_json"], "session entry")
            # Upstream retains empty logical nodes for transcript-only history.
            if entry:
                if entry.get("sessionId") != row["current_session_id"] or entry.get("updatedAt") != row["updated_at"]:
                    raise SessionStoreError("Canonical session identity or timestamp requires repair")
                current_window = connection.execute("SELECT * FROM session_windows WHERE session_id = ?", (row["current_session_id"],)).fetchone()
                if current_window:
                    entry.update(_window_fields(current_window))
                for key, value in session_key_fields(row["session_key"]).items():
                    entry.setdefault(key, value)
                entry["sessionFile"] = _marker(path, agent_id, entry["sessionId"])
                yield row["session_key"], entry
            if not include_history:
                continue
            for window in connection.execute("SELECT * FROM session_windows WHERE session_key = ? ORDER BY created_at, session_id", (row["session_key"],)):
                if entry and window["session_id"] == row["current_session_id"]:
                    continue
                historical = {key: entry[key] for key in _HISTORY_FIELDS if key in entry}
                historical.update(_window_fields(window))
                for key, value in session_key_fields(row["session_key"]).items():
                    historical.setdefault(key, value)
                historical["sessionId"] = window["session_id"]
                historical["sessionFile"] = _marker(path, agent_id, window["session_id"])
                yield row["session_key"], historical


def iter_transcript_records(state_root, agent_id, entry):
    """Yield original event objects in persisted seq order, including compaction history.

    Trajectory JSONL sidecars are separate evidence, not transcript_events rows.
    """
    path = database_path(state_root, agent_id)
    if _canonical_sessions_present(path, agent_id):
        for _, text in iter_transcript_texts(state_root, agent_id, entry["sessionId"]):
            yield _object(text, "transcript event")
        return
    session_file = entry.get("sessionFile")
    if session_file and str(session_file).startswith("sqlite:"):
        raise SessionStoreError("SQLite session marker has no canonical database")
    sessions = path.parent.parent / "sessions"
    transcript = Path(session_file) if session_file else Path(entry["sessionId"] + ".jsonl")
    if not transcript.is_absolute():
        transcript = sessions / transcript
    if not _present(transcript):
        return
    with transcript.open(encoding="utf-8", errors="replace") as handle:
        for raw in handle:
            try:
                record = json.loads(raw)
            except json.JSONDecodeError:
                continue
            if isinstance(record, dict):
                yield record


def iter_transcript_texts(state_root, agent_id, session_id, *, max_seq=None):
    """Yield (seq, event JSON text exactly as stored, decompressed) for one canonical session window."""
    path = database_path(state_root, agent_id)
    if not _canonical_sessions_present(path, agent_id):
        return
    with _database(path) as connection:
        compressed = any(row["name"] == "event_zstd" for row in connection.execute("PRAGMA table_info(transcript_events)"))
        columns = "seq, event_json, event_zstd" if compressed else "seq, event_json, NULL AS event_zstd"
        bound = "" if max_seq is None else " AND seq <= ?"
        rows = connection.execute(f"SELECT {columns} FROM transcript_events WHERE session_id = ?{bound} ORDER BY seq",
                                  (session_id,) if max_seq is None else (session_id, max_seq)).fetchall()
    decoded = iter(zstd_decompress([row["event_zstd"] for row in rows if row["event_json"] is None]))
    for row in rows:
        yield row["seq"], row["event_json"] if row["event_json"] is not None else next(decoded)


def iter_transcript_archives(state_root, agent_id, *, archive_name=None, blobs=True):
    """Yield archived (deleted or reset) transcript rows, with their stored blob unless `blobs` is false, oldest first."""
    path = database_path(state_root, agent_id)
    if not _canonical_sessions_present(path, agent_id):
        return
    with _database(path) as connection:
        tables = {row[0] for row in connection.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
        if "session_transcript_archives" not in tables:
            return
        where = "" if archive_name is None else " WHERE archive_name = ?"
        blob = "archive_blob" if blobs else "NULL AS archive_blob"
        rows = connection.execute("SELECT session_id, session_key, reason, encoding, archive_name, archive_sha256, created_at, length(archive_blob) AS archive_bytes, "
                                  f"{blob} FROM session_transcript_archives{where} ORDER BY created_at, archive_name",
                                  () if archive_name is None else (archive_name,)).fetchall()
    for row in rows:
        yield dict(row, archive_blob=None if row["archive_blob"] is None else bytes(row["archive_blob"]))


def iter_assistant_records(state_root, agent_id, cursors, archives):
    """Yield (session_id, session_key, record, after_tool_result) for assistant transcript records not read before.

    `after_tool_result` says whether the row just before the record, in its session,
    was a tool result (None when the store does not say). Live rows resume after each
    session's last seq in `cursors`; the row at the cursor is context, not yielded
    again. A deleted or reset session's rows are gone, so its archived transcript is
    read once and its name kept in `archives`. Both arguments are caller-owned caches
    and are updated here; losing them only repeats reads, since a record keeps its id
    in both places.
    """
    path = database_path(state_root, agent_id)
    if not _canonical_sessions_present(path, agent_id):
        return
    found = []  # (session_id, session_key, text or None when compressed, blob, is_jsonl, after_tool_result)
    with _database(path) as connection:
        tables = {row[0] for row in connection.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
        if "transcript_events" in tables:
            columns = {row["name"] for row in connection.execute("PRAGMA table_info(transcript_events)")}
            roles = "message_role" in columns
            # Payloads are loaded for assistant rows only; other rows just say what they were.
            wanted = "e.message_role = 'assistant'" if roles else "1"
            fields = ", ".join((
                "e.seq", "e.message_role AS role" if roles else "NULL AS role",
                f"CASE WHEN {wanted} THEN e.event_json END AS event_json",
                f"CASE WHEN {wanted} THEN e.event_zstd END AS event_zstd" if "event_zstd" in columns else "NULL AS event_zstd"))
            # The primary key answers this without touching transcript payloads.
            heads = connection.execute("SELECT session_id, MAX(seq) AS seq FROM transcript_events GROUP BY session_id").fetchall()
            for head in heads:
                after = cursors.get(head["session_id"], -1)
                if head["seq"] <= after:
                    continue
                window = connection.execute("SELECT session_key FROM session_windows WHERE session_id = ?", (head["session_id"],)).fetchone()
                after_tool = False if roles else None
                for row in connection.execute(f"SELECT {fields} FROM transcript_events e WHERE e.session_id = ? AND e.seq >= ? ORDER BY e.seq", (head["session_id"], max(after, 0))):
                    if window and row["seq"] > after and (row["event_json"] is not None or row["event_zstd"] is not None):
                        found.append((head["session_id"], window["session_key"], row["event_json"], row["event_zstd"], False, after_tool))
                    after_tool = row["role"] == "toolResult" if roles else None
                cursors[head["session_id"]] = head["seq"]
            for gone in set(cursors) - {head["session_id"] for head in heads}:
                del cursors[gone]
        if "session_transcript_archives" in tables:
            for row in connection.execute("SELECT session_id, session_key, archive_name, encoding, archive_blob FROM session_transcript_archives ORDER BY created_at, archive_name"):
                if row["archive_name"] not in archives:
                    archives.append(row["archive_name"])
                    text = None if row["encoding"] == "zstd" else bytes(row["archive_blob"]).decode("utf-8", errors="replace")
                    found.append((row["session_id"], row["session_key"], text, row["archive_blob"], True, False))
    decoded = iter(zstd_decompress([blob for _, _, text, blob, _, _ in found if text is None]))
    for session_id, session_key, text, _, is_jsonl, after_tool in found:
        text = text if text is not None else next(decoded)
        for raw in (text.split("\n") if is_jsonl else [text]):
            try:
                record = json.loads(raw)
            except json.JSONDecodeError:
                continue
            message = record.get("message") if isinstance(record, dict) else None
            role = message.get("role") if isinstance(message, dict) else None
            if role == "assistant":
                yield session_id, session_key, record, after_tool
            if is_jsonl:
                after_tool = role == "toolResult"


def iter_subagent_runs(state_root):
    """Yield the gateway's sub-agent run registry payloads (shared state database)."""
    path = Path(state_root) / "state" / "openclaw.sqlite"
    if not _present(path):
        return
    with _database(path) as connection:
        tables = {row[0] for row in connection.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
        if "subagent_runs" not in tables:
            return
        rows = connection.execute("SELECT run_id, payload_json FROM subagent_runs ORDER BY created_at, run_id").fetchall()
    for row in rows:
        yield dict(_object(row["payload_json"], "sub-agent run"), runId=row["run_id"])


def iter_trajectory_events(state_root, agent_id):
    """Yield the canonical provider-visible activity stream in persisted order."""
    path = database_path(state_root, agent_id)
    if not _canonical_sessions_present(path, agent_id):
        return
    with _database(path) as connection:
        tables = {row[0] for row in connection.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
        if "trajectory_runtime_events" not in tables:
            return
        columns = {row["name"] for row in connection.execute("PRAGMA table_info(trajectory_runtime_events)")}
        # OpenClaw 2026.12 keeps events of 1 KiB or more as brotli in event_payload and leaves event_json empty.
        packed = {"event_payload", "event_codec", "event_utf8_bytes"} <= columns
        rows = connection.execute(
            "SELECT session_id, seq, run_id, event_json, created_at"
            + (", event_payload, event_codec, event_utf8_bytes" if packed else "")
            + " FROM trajectory_runtime_events ORDER BY created_at, session_id, seq"
        ).fetchall()
    texts = [row["event_json"] for row in rows]
    coded = [index for index, row in enumerate(rows) if packed and row["event_codec"] is not None]
    if any(rows[index]["event_codec"] != "br" for index in coded):
        raise SessionStoreError("Unsupported trajectory payload codec")
    for index, text in zip(coded, brotli_decompress([(rows[index]["event_payload"], rows[index]["event_utf8_bytes"]) for index in coded])):
        texts[index] = text
    for row, text in zip(rows, texts):
        event = _object(text, "trajectory event")
        yield {
            "agent": agent_id,
            "sessionId": row["session_id"],
            "seq": row["seq"],
            "runId": row["run_id"],
            "createdAt": row["created_at"],
            "event": event,
            "sourcePath": str(path),
        }
