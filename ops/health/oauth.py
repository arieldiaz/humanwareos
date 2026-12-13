"""What the Oura and Withings importers share: tokens, one-time authorization, and a sync run.

A provider module (oura.py, withings.py) says how its API looks; this file does the rest.
Credentials are never read from a file or printed: the client id, client secret and refresh
token arrive in the environment (see IMPORTERS.md) and a rotated refresh token goes back to the
secret manager. Standard library only.
"""
from __future__ import annotations

import argparse
import base64
from datetime import datetime
import fcntl
import hashlib
import http.server
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import webbrowser
from zoneinfo import ZoneInfo

sys.dont_write_bytecode = True
import health  # noqa: E402

REDIRECT_PORT = 8765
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
    authorize_url = ""
    scope = ""
    pkce = False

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

    @property
    def prefix(self) -> str:
        return self.name.upper()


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


def doppler_store(name: str, value: str, env=os.environ, run=subprocess.run) -> None:
    """Writes one secret through the host's personal Doppler login, the value on standard input.

    The per-service tokens that hydrate the environment are read-only, so a rotated refresh
    token is written back the way the ingest service stores user tokens: key name to
    Doppler, value only ever in memory and a pipe.
    """
    project, config = env.get("HUMANWARE_HEALTH_DOPPLER_PROJECT"), env.get("HUMANWARE_HEALTH_DOPPLER_CONFIG")
    if not (project and config):
        raise ProviderError("HUMANWARE_HEALTH_DOPPLER_PROJECT and HUMANWARE_HEALTH_DOPPLER_CONFIG name where refresh tokens are stored; they are not set")
    binary = env.get("HUMANWARE_DOPPLER_BIN") or shutil.which("doppler") or "/opt/homebrew/bin/doppler"
    clean = {k: v for k, v in env.items() if k != "DOPPLER_TOKEN"}
    try:
        result = run([binary, "secrets", "set", name, "--project", project, "--config", config, "--no-check-version", "--silent"],
                     input=value.encode(), capture_output=True, timeout=30, env=clean)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise ProviderError(f"could not store {name}: {type(error).__name__}") from None
    if result.returncode != 0:
        raise ProviderError(f"could not store {name}: doppler exited {result.returncode}")


def credentials(provider: Provider, env, refresh: bool = True) -> dict:
    wanted = ["CLIENT_ID", "CLIENT_SECRET"] + (["REFRESH_TOKEN"] if refresh else [])
    found = {name: env.get(f"{provider.prefix}_{name}") for name in wanted}
    missing = [f"{provider.prefix}_{n}" for n, v in found.items() if not v]
    if missing:
        raise ProviderError(f"missing {', '.join(missing)}; run through the instance's health run.sh so they resolve from the secret manager")
    return found


def exchange(provider: Provider, fields: dict, send, store, rotate: bool) -> dict:
    """Trades a code or a refresh token for tokens, and stores the new refresh token before anything else uses it."""
    url, form = provider.token_request(fields)
    try:
        tokens = provider.tokens(send("POST", url, form=form))
    except ProviderError as error:
        raise ProviderError(f"{provider.name} refused the token request ({error}); if it keeps happening, authorize again") from None
    if rotate and tokens.get("refresh_token"):
        name = f"{provider.prefix}_REFRESH_TOKEN"
        for attempt in range(3):
            try:
                store(name, tokens["refresh_token"])
                break
            except ProviderError as error:
                if attempt == 2:
                    raise ProviderError(f"{provider.name} issued a new refresh token that could not be stored ({error}); authorize again with `auth`") from None
                time.sleep(PAUSE)
    return tokens


def authorize(provider: Provider, env, send, store, announce, port: int = REDIRECT_PORT, wait: float = 300) -> dict:
    """The one-time approval: print a URL, catch the browser's redirect on this machine, store the refresh token.

    The code is traded the moment it arrives (Withings' lives thirty seconds). Nothing about
    the tokens is printed.
    """
    keys = credentials(provider, env, refresh=False)
    state = secrets.token_urlsafe(24)
    verifier = secrets.token_urlsafe(48) if provider.pkce else None
    received: dict = {}

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            parts = urllib.parse.urlsplit(self.path)
            query = dict(urllib.parse.parse_qsl(parts.query))
            ok = parts.path == "/callback" and query.get("state") == state and (query.get("code") or query.get("error"))
            if ok:
                received.update(code=query.get("code"), error=query.get("error"))
            self.send_response(200 if ok else 400)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.end_headers()
            self.wfile.write((f"{provider.name}: authorized. You can close this tab." if ok and not query.get("error") else "Not completed. Go back to the terminal.").encode())

        def log_message(self, *_):
            pass

    server = http.server.HTTPServer(("127.0.0.1", port), Handler)
    server.timeout = 0.5
    redirect_uri = f"http://localhost:{server.server_address[1]}/callback"
    params = {"response_type": "code", "client_id": keys["CLIENT_ID"], "redirect_uri": redirect_uri, "state": state, **provider.authorize_params(keys["CLIENT_ID"], redirect_uri)}
    if verifier:
        challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
        params.update(code_challenge=challenge, code_challenge_method="S256")
    url = f"{provider.authorize_url}?{urllib.parse.urlencode(params, quote_via=urllib.parse.quote)}"
    announce(url)
    deadline = time.monotonic() + wait
    try:
        while not received and time.monotonic() < deadline:
            server.handle_request()
    finally:
        server.server_close()
    if not received:
        raise ProviderError("no approval arrived in time; run `auth` again")
    if received.get("error") or not received.get("code"):
        raise ProviderError(f"{provider.name} did not authorize: {received.get('error') or 'no code'}")
    fields = {"grant_type": "authorization_code", "client_id": keys["CLIENT_ID"], "client_secret": keys["CLIENT_SECRET"],
              "code": received["code"], "redirect_uri": redirect_uri, **({"code_verifier": verifier} if verifier else {})}
    tokens = exchange(provider, fields, send, store, rotate=True)
    if not tokens.get("refresh_token"):
        raise ProviderError(f"{provider.name} returned no refresh token")
    return {"provider": provider.name, "authorized": True, "stored": f"{provider.prefix}_REFRESH_TOKEN"}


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


def sync(provider: Provider, env, root: Path, zone: ZoneInfo, now: datetime, send, store, since: str | None = None) -> dict:
    """Pulls what changed since the last good run and writes it through the health log.

    The refresh token is rotated first and stored before the new access token is used.
    State moves forward only after every event is on file, so a failed run is repeated
    from the same place; writing an event twice changes nothing.
    """
    keys = credentials(provider, env)
    directory = state_dir(root)
    directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    with open(directory / f"{provider.name}.lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        path = directory / f"{provider.name}.json"
        state = load_state(path)
        tokens = exchange(provider, {"grant_type": "refresh_token", "client_id": keys["CLIENT_ID"], "client_secret": keys["CLIENT_SECRET"],
                                     "refresh_token": keys["REFRESH_TOKEN"]}, send, store, rotate=True)
        events, state, skipped = provider.pull(tokens["access_token"], state, send, now, zone, since)
        counts = {"created": 0, "revised": 0, "unchanged": 0, "removed": 0}
        with health.Log(root, zone, now) as log:
            for event in events:
                try:
                    counts[log.upsert(event)[1]] += 1
                except health.HealthError as error:
                    skipped.append(f"{event.get('externalId')}: {error}")
        state["lastSuccessAt"] = now.isoformat(timespec="seconds")
        save_state(path, state)
    result = {"provider": provider.name, "fetched": len(events), **counts, "skipped": len(skipped)}
    if skipped:
        result["skippedFirst"] = skipped[:5]
    return result


def cli(provider: Provider, argv: list[str] | None = None, env=None, send=transport, store=None, stdout=sys.stdout, now: datetime | None = None) -> int:
    env = os.environ if env is None else env
    store = store or (lambda name, value: doppler_store(name, value, env))
    parser = argparse.ArgumentParser(description=f"{provider.name} importer for the health event log.")
    parser.add_argument("--tz", default=env.get("HUMANWARE_TIME_ZONE") or env.get("TZ"), help="IANA time zone that decides which day an event belongs to")
    commands = parser.add_subparsers(dest="command", required=True)
    pulled = commands.add_parser("sync", help="pull what changed since the last good run (the whole history the first time)")
    pulled.add_argument("--since", help="YYYY-MM-DD: start here instead of at the last run, to backfill again")
    commands.add_parser("auth", help="one time: approve access in a browser and store the refresh token")
    args = parser.parse_args(argv)
    try:
        if not args.tz:
            raise ProviderError("name the time zone with --tz or HUMANWARE_TIME_ZONE")
        try:
            zone = ZoneInfo(args.tz)
        except Exception:
            raise ProviderError(f"unknown time zone {args.tz}") from None
        if args.command == "auth":
            result = authorize(provider, env, send, store, announce=lambda url: print(f"Open this in a browser on this machine and approve access:\n\n{url}\n", file=sys.stderr) or webbrowser.open(url))
        else:
            if not env.get(f"{provider.prefix}_REFRESH_TOKEN"):
                print(f"health: {provider.name} is not authorized yet; run `{provider.name}.py auth` once", file=sys.stderr)
                return NOT_AUTHORIZED
            if args.since:
                try:
                    datetime.fromisoformat(args.since)
                except ValueError:
                    raise ProviderError("--since is YYYY-MM-DD") from None
            result = sync(provider, env, health.data_root(), zone, (now or datetime.now(zone)).astimezone(zone), send, store, args.since)
    except (ProviderError, health.HealthError) as error:
        print(f"health: {provider.name}: {error}", file=sys.stderr)
        return 1
    except OSError as error:
        print(f"health: {provider.name}: {type(error).__name__}: {error}", file=sys.stderr)
        return 1
    json.dump(result, stdout, indent=2)
    stdout.write("\n")
    return 0
