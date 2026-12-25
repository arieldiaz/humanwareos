"""What the Oura and Withings importers share: credentials, tokens and a sync run.

A provider module (oura.py, withings.py) says how its API looks; this file does the rest.
Credentials live in one file per provider, written whole by temp file and rename (see
IMPORTERS.md): the client id, client secret and refresh token are never printed, and a rotated
refresh token goes back to that file. Standard library only.
"""
from __future__ import annotations

import argparse
from datetime import datetime
import fcntl
import json
import os
from pathlib import Path
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from zoneinfo import ZoneInfo

sys.dont_write_bytecode = True
import health  # noqa: E402

CREDENTIALS_ENV = "HUMANWARE_HEALTH_CREDENTIALS_DIR"
CREDENTIAL_FIELDS = ("clientId", "clientSecret", "refreshToken")
USER_AGENT = "humanwareos-health/1"
PAUSE = 2.0
NOT_AUTHORIZED = 3


class ProviderError(Exception):
    """A failure with a message that is safe to print: it never carries a token or a secret."""


def state_dir(root: Path) -> Path:
    return root / "operations" / "state" / "health"


class Provider:
    """What differs between providers. Subclasses fill in the class attributes and the methods."""

    name = ""
    authorize_url = ""  # only a provider with a connect page sets these two
    scope = ""

    def authorize_params(self, client_id: str, redirect_uri: str) -> dict:
        raise NotImplementedError

    def token_request(self, fields: dict) -> tuple[str, dict]:
        """The URL and form that turn `fields` (a code or a refresh token, plus client credentials) into tokens."""
        raise NotImplementedError

    def tokens(self, response: dict) -> dict:
        """access_token and refresh_token out of the provider's token response."""
        raise NotImplementedError

    def pull(self, access_token: str, state: dict, transport, now: datetime, zone: ZoneInfo, since: str | None) -> tuple[list[dict], dict, list[str]]:
        """Events since the last sync, the state to keep if they are written, and any records skipped."""
        raise NotImplementedError


def transport(method: str, url: str, *, headers: dict | None = None, form: dict | None = None, query: dict | None = None, timeout: int = 60) -> dict:
    """One HTTP call returning JSON. Waits out rate limits and brief outages; never echoes a body that may hold a token."""
    if query:
        url += ("&" if "?" in url else "?") + urllib.parse.urlencode(query)
    body = urllib.parse.urlencode(form).encode() if form is not None else None
    request_headers = {"User-Agent": USER_AGENT, "Accept": "application/json", **(headers or {})}
    last = ""
    for attempt in range(4):
        try:
            request = urllib.request.Request(url, data=body, method=method, headers=request_headers)
            with urllib.request.urlopen(request, timeout=timeout) as response:
                return json.load(response)
        except urllib.error.HTTPError as error:
            detail = ""
            try:
                parsed = json.load(error)
                detail = " ".join(str(parsed[k])[:120] for k in ("error", "error_description", "detail", "message") if isinstance(parsed, dict) and k in parsed)
            except (ValueError, OSError):
                pass
            error.close()
            last = f"HTTP {error.code} {detail}".strip()
            if error.code == 429 or error.code >= 500:
                wait = error.headers.get("Retry-After", "")
                time.sleep(min(int(wait), 120) if wait.isdigit() else PAUSE * (attempt + 1))
                continue
            raise ProviderError(f"{urllib.parse.urlsplit(url).netloc}: {last}") from None
        except (urllib.error.URLError, TimeoutError, ValueError, OSError) as error:
            last = type(error).__name__
            time.sleep(PAUSE * (attempt + 1))
    raise ProviderError(f"{urllib.parse.urlsplit(url).netloc}: gave up after retries ({last})")


def credentials_path(name: str, env) -> Path:
    directory = env.get(CREDENTIALS_ENV)
    if not directory:
        raise ProviderError(f"{CREDENTIALS_ENV} names the directory that holds credentials; it is not set")
    return Path(directory) / f"{name}.json"


def load_credentials(name: str, env) -> dict:
    """The stored client id, client secret and refresh token; `{}` when nothing is stored yet."""
    path = credentials_path(name, env)
    try:
        data = json.loads(path.read_text())
    except FileNotFoundError:
        return {}
    except (OSError, ValueError):
        raise ProviderError(f"the {name} credentials file cannot be read") from None
    if not isinstance(data, dict):
        raise ProviderError(f"the {name} credentials file is not what this program writes")
    return {key: data[key] for key in CREDENTIAL_FIELDS if isinstance(data.get(key), str) and data[key]}


def write_credentials(name: str, env, values: dict) -> None:
    """Replaces the whole file: a temp file in the same 0700 directory (created 0600), then a rename."""
    path = credentials_path(name, env)
    try:
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        os.chmod(path.parent, 0o700)
        descriptor, temporary = tempfile.mkstemp(dir=path.parent, prefix=f".{name}.", suffix=".tmp")
        try:
            with os.fdopen(descriptor, "w") as handle:
                json.dump({key: values[key] for key in CREDENTIAL_FIELDS if values.get(key)}, handle)
                handle.write("\n")
                handle.flush()
                os.fsync(handle.fileno())
            os.replace(temporary, path)
        except BaseException:
            try:
                os.unlink(temporary)
            except OSError:
                pass
            raise
    except OSError as error:
        raise ProviderError(f"could not write the {name} credentials file ({type(error).__name__})") from None


def update_credentials(name: str, env, **changes) -> dict:
    """Changes some fields and keeps the rest. Writers take turns on the directory, so none reads and rewrites a stale copy."""
    path = credentials_path(name, env)
    try:
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        descriptor = os.open(path.parent, os.O_RDONLY)
    except OSError as error:
        raise ProviderError(f"could not write the {name} credentials file ({type(error).__name__})") from None
    try:
        fcntl.flock(descriptor, fcntl.LOCK_EX)
        values = {**load_credentials(name, env), **changes}
        write_credentials(name, env, values)
        return values
    finally:
        os.close(descriptor)


def delete_credentials(name: str, env) -> bool:
    """The revoke path: the stored file is removed. False when there was nothing to remove."""
    try:
        credentials_path(name, env).unlink()
        return True
    except FileNotFoundError:
        return False
    except OSError as error:
        raise ProviderError(f"could not remove the {name} credentials file ({type(error).__name__})") from None


def exchange(provider: Provider, fields: dict, send, store, rotate: bool) -> dict:
    """Trades a code or a refresh token for tokens, and stores the new refresh token before anything else uses it."""
    url, form = provider.token_request(fields)
    try:
        tokens = provider.tokens(send("POST", url, form=form))
    except ProviderError as error:
        raise ProviderError(f"{provider.name} refused the token request ({error}); if it keeps happening, connect it again") from None
    if rotate and tokens.get("refresh_token"):
        for attempt in range(3):
            try:
                store(tokens["refresh_token"])
                break
            except ProviderError as error:
                if attempt == 2:
                    raise ProviderError(f"{provider.name} issued a new refresh token that could not be stored ({error}); connect it again") from None
                time.sleep(PAUSE)
    return tokens


def load_state(path: Path) -> dict:
    try:
        state = json.loads(path.read_text())
        return state if isinstance(state, dict) else {}
    except (OSError, ValueError):
        return {}


def save_state(path: Path, state: dict) -> None:
    temp = path.with_name(path.name + ".tmp")
    temp.write_text(json.dumps(state, indent=2) + "\n")
    os.chmod(temp, 0o600)
    os.replace(temp, path)


def sync(provider: Provider, env, root: Path, zone: ZoneInfo, now: datetime, send, since: str | None = None) -> dict:
    """Pulls what changed since the last good run and writes it through the health log.

    The refresh token is rotated first and stored before the new access token is used.
    State moves forward only after every event is on file, so a failed run is repeated
    from the same place; writing an event twice changes nothing.
    """
    directory = state_dir(root)
    directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    with open(directory / f"{provider.name}.lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        # Read once the lock is held, so a run that waited uses the token the run before it stored.
        keys = load_credentials(provider.name, env)
        missing = [name for name in CREDENTIAL_FIELDS if not keys.get(name)]
        if missing:
            raise ProviderError(f"the {provider.name} credentials file lacks {', '.join(missing)}")
        path = directory / f"{provider.name}.json"
        state = load_state(path)
        tokens = exchange(provider, {"grant_type": "refresh_token", "client_id": keys["clientId"], "client_secret": keys["clientSecret"],
                                     "refresh_token": keys["refreshToken"]}, send,
                          lambda token: update_credentials(provider.name, env, refreshToken=token), rotate=True)
        events, state, skipped = provider.pull(tokens["access_token"], state, send, now, zone, since)
        counts = {"created": 0, "revised": 0, "unchanged": 0, "removed": 0}
        with health.Log(root, zone, now) as log:
            for event in events:
                try:
                    counts[log.upsert(event)[1]] += 1
                except health.HealthError as error:
                    skipped.append(f"{event.get('externalId')}: {error}")
        result = {"provider": provider.name, "fetched": len(events), **counts, "skipped": len(skipped)}
        state["lastSuccessAt"] = now.isoformat(timespec="seconds")
        state["lastCounts"] = {key: value for key, value in result.items() if key != "provider"}
        save_state(path, state)
    if skipped:
        result["skippedFirst"] = skipped[:5]
    return result


def cli(provider: Provider, argv: list[str] | None = None, env=None, send=transport, stdout=sys.stdout, now: datetime | None = None) -> int:
    env = os.environ if env is None else env
    parser = argparse.ArgumentParser(description=f"{provider.name} importer for the health event log.")
    parser.add_argument("--tz", default=env.get("HUMANWARE_TIME_ZONE") or env.get("TZ"), help="IANA time zone that decides which day an event belongs to")
    commands = parser.add_subparsers(dest="command", required=True)
    pulled = commands.add_parser("sync", help="pull what changed since the last good run (the whole history the first time)")
    pulled.add_argument("--since", help="YYYY-MM-DD: start here instead of at the last run, to backfill again")
    args = parser.parse_args(argv)
    try:
        if not args.tz:
            raise ProviderError("name the time zone with --tz or HUMANWARE_TIME_ZONE")
        try:
            zone = ZoneInfo(args.tz)
        except Exception:
            raise ProviderError(f"unknown time zone {args.tz}") from None
        if not load_credentials(provider.name, env).get("refreshToken"):
            print(f"health: {provider.name} is not authorized yet; connect it first (IMPORTERS.md)", file=sys.stderr)
            return NOT_AUTHORIZED
        if args.since:
            try:
                datetime.fromisoformat(args.since)
            except ValueError:
                raise ProviderError("--since is YYYY-MM-DD") from None
        result = sync(provider, env, health.data_root(), zone, (now or datetime.now(zone)).astimezone(zone), send, args.since)
    except (ProviderError, health.HealthError) as error:
        print(f"health: {provider.name}: {error}", file=sys.stderr)
        return 1
    except OSError as error:
        print(f"health: {provider.name}: {type(error).__name__}: {error}", file=sys.stderr)
        return 1
    json.dump(result, stdout, indent=2)
    stdout.write("\n")
    return 0
