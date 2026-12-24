#!/usr/bin/env python3
"""The page where the owner connects Withings from a phone: keys, one sign-in at Withings, then "connected".

A small loopback service the instance's web server mounts on the private origin (IMPORTERS.md).
The owner types the Withings developer app's client id and secret once; they are saved, with the
refresh token that follows, in the one credentials file `oauth.py` keeps (never in a response, a
URL, a log line or the sync state). Connect sends the browser to Withings with a random state
that works once for ten minutes; the callback trades the code at once, stores the refresh token
and starts `withings.py sync` for the whole history. Disconnect deletes the file.

It lives in `services/withings/` so a deploy restarts it when this file changes (scripts/openclaw-cutover.sh);
it imports `health`, `oauth` and `withings` from `ops/health`, whose changes alone do not restart it.

Instance choices: `config/services/withings.json` (`listen`, loopback only; `mount`, default
`/withings/`) and the private origin from `config/surfaces/domain.json`. Standard library only.
"""
from __future__ import annotations

import base64
from datetime import datetime
import hashlib
import html
import http.server
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import threading
import time
import urllib.parse

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
HEALTH = HERE.parents[1] / "ops" / "health"  # the importers and the credentials file's owner, one directory over
sys.path.insert(0, str(HEALTH))
import health  # noqa: E402
import oauth  # noqa: E402
import withings  # noqa: E402

STATE_SECONDS = 600
MAX_PENDING = 20
MAX_BODY = 4096
KEY = re.compile(r"[\x21-\x7e]{8,200}")  # printable ASCII, no spaces: what a Withings key looks like
LOOPBACK = ("127.0.0.1", "::1", "localhost")
DASHBOARD = "https://developer.withings.com/dashboard/"  # where the owner creates the app whose keys the page asks for

STYLE = """:root{color-scheme:light dark;--bg:#f6f7f8;--panel:#fff;--line:#d9dee5;--ink:#171a1f;--muted:#69717d;--accent:#2869d8;--bad:#c52f35;--ok:#1d7f4e;font-family:-apple-system,BlinkMacSystemFont,"SF Pro Text","Segoe UI",sans-serif}
@media(prefers-color-scheme:dark){:root{--bg:#0b0d10;--panel:#14171c;--line:#2a3038;--ink:#e8ecf1;--muted:#929ba7;--accent:#79a8ff;--bad:#f85149;--ok:#56d364}}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--ink)}
main{width:min(560px,100%);margin:0 auto;padding:40px 20px 80px}
.eyebrow{color:var(--muted);font-size:12px;font-weight:650;letter-spacing:.08em;text-transform:uppercase;margin:0}
h1{margin:6px 0 10px;font-size:28px;letter-spacing:-.02em}
.lede{color:var(--muted);margin:0 0 22px;line-height:1.5}
form,.panel{display:grid;gap:14px;padding:18px;margin-bottom:16px;border:1px solid var(--line);border-radius:12px;background:var(--panel)}
label{display:grid;gap:6px;font-size:13px;font-weight:600}
input{font:inherit;padding:9px 10px;border:1px solid var(--line);border-radius:8px;background:var(--bg);color:var(--ink);min-width:0}
input:focus-visible,button:focus-visible{outline:2px solid var(--accent);outline-offset:2px}
.hint{font-weight:400;color:var(--muted);font-size:12px}
button{font:inherit;font-weight:600;padding:9px 14px;border-radius:8px;border:1px solid var(--line);background:var(--panel);color:var(--ink);cursor:pointer}
button.primary{background:var(--accent);border-color:var(--accent);color:#fff}
.row{display:flex;gap:10px}
.row input{flex:1;font:13px ui-monospace,SFMono-Regular,Menlo,monospace}
p{margin:0;line-height:1.5}
a{color:var(--accent)}
.notice{margin:0 0 16px;font-size:14px}
.notice.bad{color:var(--bad)}
.notice.ok{color:var(--ok)}
.muted{color:var(--muted);font-size:13px}
"""
SCRIPT = """const b=document.getElementById('copy');if(b){b.addEventListener('click',async()=>{const f=document.getElementById('cb');try{await navigator.clipboard.writeText(f.value);b.textContent='Copied'}catch(e){f.select();b.textContent='Select and copy'}})}"""


def digest(text: str) -> str:
    return "'sha256-" + base64.b64encode(hashlib.sha256(text.encode()).digest()).decode() + "'"


# The page loads nothing: its one style and one script are pinned by hash, and nothing may frame it.
POLICY = f"default-src 'none'; style-src {digest(STYLE)}; script-src {digest(SCRIPT)}; base-uri 'none'; frame-ancestors 'none'"


def keys_look_right(client_id: str, client_secret: str) -> bool:
    return bool(KEY.fullmatch(client_id) and KEY.fullmatch(client_secret))


def when(stamp) -> str:
    try:
        return datetime.fromisoformat(stamp).strftime("%b %d, %Y, %I:%M %p")
    except (TypeError, ValueError):
        return ""


class Connect:
    """What the page does. `send` is the HTTP transport to Withings and `spawn` starts the sync, both replaceable in tests."""

    def __init__(self, origin: str, env, data_root: Path, send=oauth.transport, spawn=None, clock=time.monotonic, log=None, mount: str = "/withings/"):
        self.origin = origin.rstrip("/")
        self.mount = mount if mount.endswith("/") else mount + "/"
        self.env, self.data_root, self.send, self.clock = env, Path(data_root), send, clock
        self.spawn = spawn or self.start_process
        self.log = log or (lambda line: print(line, file=sys.stderr, flush=True))
        self.provider = withings.Withings()
        self.pending: dict[str, float] = {}
        self.child = None
        self.lock = threading.Lock()

    @property
    def page_url(self) -> str:
        return self.origin + self.mount

    @property
    def callback_url(self) -> str:
        return self.page_url + "callback"

    @staticmethod
    def start_process(argv, env):
        return subprocess.Popen(argv, env=dict(env), stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, start_new_session=True)

    def same_origin(self, headers) -> bool:
        origin, referer = headers.get("Origin"), headers.get("Referer")
        if origin:
            return origin == self.origin
        return bool(referer) and (referer == self.origin or referer.startswith(self.origin + "/"))

    # The page -------------------------------------------------------------------------------

    def syncing(self) -> bool:
        return self.child is not None and self.child.poll() is None

    def page(self, status: int = 200, notice: str = "", good: bool = False) -> tuple:
        try:
            stored, broken = oauth.load_credentials("withings", self.env), False
        except oauth.ProviderError:
            stored, broken = {}, True
        connected = bool(stored.get("refreshToken"))
        saved = bool(stored.get("clientId") and stored.get("clientSecret"))
        running = connected and self.syncing()
        body = [f'<p class="eyebrow">HumanwareOS</p><h1>{"Withings is connected" if connected else "Connect Withings"}</h1>']
        if notice:
            body.append(f'<p class="notice {"ok" if good else "bad"}" role="status">{html.escape(notice)}</p>')
        if broken:
            body.append('<p class="notice bad">The stored credentials file cannot be read. Disconnect deletes it so you can start again.</p>')
        if connected:
            body.append(self.status_panel(running))
        elif not broken:
            body.append('<p class="lede">Weight, body composition and blood pressure from your Withings account, read only. Your keys stay on the host in one private file and are never shown again.</p>')
            body.append(f'<div class="panel"><p><strong>1. Create a Withings app.</strong> Open the <a href="{DASHBOARD}" target="_blank" rel="noopener">Withings developer dashboard</a>, '
                        'sign in with your Withings account and create an application. It is free. When it asks for a callback URL, use this one:</p>'
                        f'<div class="row"><input id="cb" readonly value="{html.escape(self.callback_url)}" aria-label="Callback URL"><button id="copy" type="button">Copy</button></div></div>')
            body.append('<form method="post" action="' + html.escape(self.mount) + 'connect" autocomplete="off">'
                        '<p><strong>2. Paste its keys.</strong> Withings then shows the app&#x27;s client ID and client secret. Copy both here.</p>'
                        f'<label>Client ID<input name="client_id" type="text" autocomplete="off" autocapitalize="none" spellcheck="false"{"" if saved else " required"}></label>'
                        f'<label>Client secret<input name="client_secret" type="password" autocomplete="off" autocapitalize="none" spellcheck="false"{"" if saved else " required"}>'
                        + ('<span class="hint">Keys are saved. Leave both blank to use them again, or enter new ones.</span>' if saved else
                           '<span class="hint">Saved on the host and never shown again.</span>')
                        + '</label><p><strong>3. Connect.</strong> You sign in at Withings with the account that has your scale and allow access, then land back here. '
                        'Your whole history is pulled, then it syncs every hour.</p>'
                        '<div class="row"><button class="primary" type="submit">Connect</button></div></form>')
        if connected or broken or saved:
            body.append('<form method="post" action="' + html.escape(self.mount) + 'disconnect"><p class="muted">Disconnect deletes the keys and the sign-in from this host. '
                        'To cut Withings off completely, also remove the app in your Withings account.</p>'
                        '<div class="row"><button type="submit">Disconnect</button></div></form>')
        refresh = '<meta http-equiv="refresh" content="5">' if running else ""
        script = f"<script>{SCRIPT}</script>" if not connected and not broken else ""
        document = ('<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">'
                    '<meta name="color-scheme" content="light dark"><meta name="robots" content="noindex"><meta name="referrer" content="same-origin">'
                    f'{refresh}<title>Withings · HumanwareOS</title><style>{STYLE}</style></head><body><main>' + "".join(body) + f"</main>{script}</body></html>")
        return status, document.encode()

    def status_panel(self, running: bool) -> str:
        state = oauth.load_state(oauth.state_dir(self.data_root) / "withings.json")
        lines = []
        if running:
            lines.append("Pulling your history from Withings now. This page refreshes itself.")
        elif self.child is not None and self.child.returncode not in (None, 0):
            lines.append(f"The first sync failed (exit {int(self.child.returncode)}); the service log says why. It tries again every hour.")
        last = when(state.get("lastSuccessAt"))
        lines.append(f"Last sync: {html.escape(last)}." if last else "No sync has finished yet; one runs every hour.")
        counts = state.get("lastCounts")
        if isinstance(counts, dict):
            parts = [f"{int(counts[key])} {label}" for key, label in (("fetched", "read"), ("created", "new"), ("revised", "updated"), ("unchanged", "unchanged"), ("skipped", "skipped"))
                     if isinstance(counts.get(key), int)]
            if parts:
                lines.append("Last run: " + ", ".join(parts) + ".")
        return '<div class="panel">' + "".join(f"<p>{line}</p>" for line in lines) + "</div>"

    # Actions --------------------------------------------------------------------------------

    def begin(self, form: dict) -> tuple:
        """Saves the keys the owner typed (or finds the saved ones) and sends the browser to Withings."""
        client_id, client_secret = form.get("client_id", "").strip(), form.get("client_secret", "").strip()
        try:
            stored = oauth.load_credentials("withings", self.env)
            if not client_id and not client_secret:
                client_id, client_secret = stored.get("clientId", ""), stored.get("clientSecret", "")
                if not (client_id and client_secret):
                    return self.page(400, "Enter the client id and the client secret.")
            elif not keys_look_right(client_id, client_secret):
                return self.page(400, "Enter both the client id and the client secret exactly as Withings shows them.")
            else:
                oauth.write_credentials("withings", self.env, {"clientId": client_id, "clientSecret": client_secret})
        except oauth.ProviderError as error:
            return self.page(500, f"Could not save the keys: {error}.")
        state = secrets.token_urlsafe(24)
        with self.lock:
            now = self.clock()
            self.pending = {key: expires for key, expires in self.pending.items() if expires > now}
            while len(self.pending) >= MAX_PENDING:
                self.pending.pop(min(self.pending, key=self.pending.get))
            self.pending[state] = now + STATE_SECONDS
        query = {"response_type": "code", "client_id": client_id, "redirect_uri": self.callback_url, "state": state,
                 **self.provider.authorize_params(client_id, self.callback_url)}
        return 303, self.provider.authorize_url + "?" + urllib.parse.urlencode(query, quote_via=urllib.parse.quote)

    def callback(self, query: dict) -> tuple:
        """The browser comes back from Withings: check the state, trade the code at once, store the token, start the sync."""
        with self.lock:
            expires = self.pending.pop(query.get("state", ""), None)
            fresh = expires is not None and self.clock() <= expires
        if not fresh:
            return self.page(400, "That sign-in link expired or was already used. Tap Connect to start again.")
        code = query.get("code", "")
        if query.get("error") or not code or len(code) > 512:
            return self.page(400, "Withings did not complete the sign-in. Your keys are saved; tap Connect to try again.")
        try:
            stored = oauth.load_credentials("withings", self.env)
            if not (stored.get("clientId") and stored.get("clientSecret")):
                return self.page(400, "The keys are no longer saved. Enter them again.")
            tokens = oauth.exchange(self.provider, {"grant_type": "authorization_code", "client_id": stored["clientId"], "client_secret": stored["clientSecret"],
                                                    "code": code, "redirect_uri": self.callback_url}, self.send,
                                    lambda token: oauth.update_credentials("withings", self.env, refreshToken=token), rotate=True)
            if not tokens.get("refresh_token"):
                raise oauth.ProviderError("withings returned no refresh token")
        except oauth.ProviderError as error:
            return self.page(502, f"Withings did not accept the sign-in: {error}. Your keys are saved; tap Connect to try again.")
        self.start_sync()
        return 303, self.page_url

    def start_sync(self) -> None:
        if self.syncing():
            return
        self.child = self.spawn([sys.executable, str(HEALTH / "withings.py"), "sync"], dict(self.env))

    def disconnect(self) -> tuple:
        try:
            oauth.delete_credentials("withings", self.env)
        except oauth.ProviderError as error:
            return self.page(500, f"Could not disconnect: {error}.")
        self.child = None
        with self.lock:
            self.pending.clear()
        return self.page(200, "Disconnected. The keys and the sign-in are deleted from this host.", good=True)


def make_handler(app: Connect):
    class Handler(http.server.BaseHTTPRequestHandler):
        server_version = "withings-connect"
        sys_version = ""

        def reply(self, status: int, body: bytes = b"", location: str = "", kind: str = "text/html; charset=utf-8") -> None:
            self.send_response(status)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            # Not no-referrer: under it a browser sends "Origin: null" with the page's own form, which the origin check refuses.
            self.send_header("Referrer-Policy", "same-origin")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Content-Security-Policy", POLICY)
            if location:
                self.send_header("Location", location)
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)

        def answer(self, result: tuple) -> None:
            if result[0] in (301, 302, 303):
                self.reply(result[0], location=result[1])
            else:
                self.reply(*result)

        def refuse(self, status: int, text: str) -> None:
            self.reply(status, text.encode(), kind="text/plain; charset=utf-8")

        def do_GET(self):
            parts = urllib.parse.urlsplit(self.path)
            query = dict(urllib.parse.parse_qsl(parts.query, max_num_fields=10))
            try:
                if parts.path == "/":
                    self.answer(app.page())
                elif parts.path == "/callback":
                    self.answer(app.callback(query))
                else:
                    self.refuse(404, "Not found")
            except Exception as error:  # a page must never show a stack trace; the type is enough for the log
                app.log(f"error {type(error).__name__}")
                self.refuse(500, "Something went wrong.")

        def do_POST(self):
            path = urllib.parse.urlsplit(self.path).path
            try:
                if path not in ("/connect", "/disconnect"):
                    return self.refuse(404, "Not found")
                if not app.same_origin(self.headers):
                    return self.refuse(403, "Refused: this page only takes forms from itself.")
                if path == "/disconnect":
                    return self.answer(app.disconnect())
                length = self.headers.get("Content-Length", "")
                if not length.isdigit() or int(length) > MAX_BODY:
                    return self.refuse(413, "Too large.")
                fields = urllib.parse.parse_qs(self.rfile.read(int(length)).decode("utf-8", "replace"), keep_blank_values=True, max_num_fields=10)
                self.answer(app.begin({key: values[0] for key, values in fields.items()}))
            except Exception as error:
                app.log(f"error {type(error).__name__}")
                self.refuse(500, "Something went wrong.")

        do_HEAD = do_GET

        def log_request(self, code="-", size="-"):
            # The path only: the callback's query holds the sign-in code.
            app.log(f"{self.command} {urllib.parse.urlsplit(self.path).path} {code}")

        def log_message(self, format, *args):  # the library's own complaints can quote the request line
            app.log(f"http: {format.split(':')[0][:60]}")

    return Handler


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, request, client_address):
        self.app.log(f"error {type(sys.exc_info()[1]).__name__}")


def serve(app: Connect, host: str, port: int) -> Server:
    if host not in LOOPBACK:
        raise ValueError("the connect page listens on loopback only")
    server = Server((host, port), make_handler(app))
    server.app = app
    return server


def runtime_json(runtime: Path, relative: str) -> dict:
    path = runtime / relative
    return json.loads(path.read_text()) if path.is_file() else {}


def main() -> int:
    runtime = Path(__file__).resolve().parents[3]
    config = runtime_json(runtime, "config/services/withings.json")
    origin = runtime_json(runtime, "config/surfaces/domain.json").get("privateOrigin", "")
    host, _, port = str(config.get("listen", "")).rpartition(":")
    try:
        if not origin.startswith("https://"):
            raise ValueError("the private origin is not set in config/surfaces/domain.json")
        app = Connect(origin, os.environ, health.data_root(), mount=config.get("mount", "/withings/"))
        server = serve(app, host, int(port))
    except (ValueError, OSError, health.HealthError) as error:
        print(f"withings-connect: {error}", file=sys.stderr)
        return 2
    print(f"withings-connect: listening on {host}:{port}; callback {app.callback_url}", file=sys.stderr, flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
