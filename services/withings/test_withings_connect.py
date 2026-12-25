"""Tests for the Withings connect page. A real local HTTP server runs the page; Withings is a fake transport,
the sync is a recorded spawn, and every key, token and path is made up."""
import http.client
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import threading
import unittest
import urllib.parse

sys.dont_write_bytecode = True
sys.path[:0] = [str(Path(__file__).resolve().parent), str(Path(__file__).resolve().parents[2] / "ops" / "health")]
import oauth  # noqa: E402
import withings  # noqa: E402
import withings_connect as wc  # noqa: E402
from test_importers import Fake, withings_fake, GROUPS, NOW, ZONE  # noqa: E402

ORIGIN = "https://private.example"
CLIENT_ID = "abcdef0123456789client"
CLIENT_SECRET = "s3cr3t-0123456789-secret-value"
NEW = "refresh-new-xyz"
OLD = "refresh-old-xyz"
ACCESS = "access-xyz"
CODE = "the-one-time-code-xyz"
TOKEN = {"status": 0, "body": {"userid": 1, "access_token": ACCESS, "refresh_token": NEW, "expires_in": 10_800, "scope": "user.metrics"}}
HIDDEN = (CLIENT_SECRET, NEW, OLD, ACCESS, CODE)


class Child:
    def __init__(self, code=None):
        self.code = code
        self.returncode = code

    def poll(self):
        return self.code


class Page(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name) / "data"
        self.creds = Path(self.tmp.name) / "creds" / "health"
        self.env = {oauth.CREDENTIALS_ENV: str(self.creds), "HUMANWARE_DATA_ROOT": str(self.root), "HUMANWARE_TIME_ZONE": ZONE}
        os.environ["HUMANWARE_DATA_ROOT"] = str(self.root)
        self.addCleanup(os.environ.pop, "HUMANWARE_DATA_ROOT", None)
        self.exchanges, self.spawned, self.logs, self.now = [], [], [], [1000.0]
        self.answer = TOKEN
        self.child = Child()

        def send(method, url, *, headers=None, form=None, query=None, timeout=60):
            self.exchanges.append({"url": url, "form": dict(form or {})})
            if isinstance(self.answer, Exception):
                raise self.answer
            return self.answer

        def spawn(argv, env):
            self.spawned.append({"argv": argv, "env": env})
            return self.child

        self.app = wc.Connect(ORIGIN, self.env, self.root, send=send, spawn=spawn, clock=lambda: self.now[0], log=self.logs.append)
        self.server = wc.serve(self.app, "127.0.0.1", 0)
        self.port = self.server.server_address[1]
        threading.Thread(target=lambda: self.server.serve_forever(poll_interval=0.01), daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.bodies = []

    # A browser, in the least way that matters here: it sends what we say and does not follow redirects.
    def request(self, method, path, form=None, headers=None, same_origin=True):
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        sent = dict(headers or {})
        body = None
        if form is not None:
            body = urllib.parse.urlencode(form)
            sent["Content-Type"] = "application/x-www-form-urlencoded"
            if same_origin:
                sent.setdefault("Origin", ORIGIN)
        connection.request(method, path, body=body, headers=sent)
        response = connection.getresponse()
        text = response.read().decode()
        result = (response.status, {k.lower(): v for k, v in response.getheaders()}, text)
        self.bodies.append(json.dumps(result))
        connection.close()
        return result

    def stored(self):
        return json.loads((self.creds / "withings.json").read_text())

    def connect(self, client_id=CLIENT_ID, secret=CLIENT_SECRET):
        status, headers, _ = self.request("POST", "/connect", {"client_id": client_id, "client_secret": secret})
        self.assertEqual(status, 303)
        query = dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(headers["location"]).query))
        return headers["location"], query

    def callback(self, state, code=CODE, **extra):
        return self.request("GET", "/callback?" + urllib.parse.urlencode({"code": code, "state": state, **extra}))

    # ------------------------------------------------------------------------------------

    def test_before_anything_the_page_shows_the_callback_to_register_and_two_empty_fields(self):
        status, headers, page = self.request("GET", "/")
        self.assertEqual(status, 200)
        self.assertIn(f'value="{ORIGIN}/withings/callback"', page)
        self.assertIn('id="copy"', page)
        steps = [page.index(step) for step in ("1. Create a Withings app.", 'href="https://developer.withings.com/dashboard/"', "callback", "2. Paste its keys.", 'name="client_id"', "3. Connect.", "Connect</button>")]
        self.assertEqual(steps, sorted(steps), "the page walks the owner through it in the order he does it")
        self.assertIn('name="client_secret" type="password" autocomplete="off"', page)
        self.assertIn("Connect</button>", page)
        self.assertNotIn("Disconnect", page)
        self.assertEqual(headers["cache-control"], "no-store")
        self.assertIn("default-src 'none'", headers["content-security-policy"])
        self.assertIn(wc.digest(wc.SCRIPT), headers["content-security-policy"])
        self.assertIn(wc.digest(wc.STYLE), headers["content-security-policy"])
        self.assertEqual(headers["referrer-policy"], "same-origin", "no-referrer would make a browser post the form with Origin: null")
        self.assertIn('<meta name="referrer" content="same-origin">', page)

    def test_connect_saves_the_keys_and_sends_the_browser_to_withings_with_a_fresh_state(self):
        location, query = self.connect()
        self.assertTrue(location.startswith("https://account.withings.com/oauth2_user/authorize2?"))
        self.assertEqual({k: query[k] for k in ("response_type", "client_id", "redirect_uri", "scope")},
                         {"response_type": "code", "client_id": CLIENT_ID, "redirect_uri": f"{ORIGIN}/withings/callback", "scope": "user.metrics"})
        self.assertGreaterEqual(len(query["state"]), 24)
        self.assertNotIn(CLIENT_SECRET, location)
        self.assertEqual(self.stored(), {"clientId": CLIENT_ID, "clientSecret": CLIENT_SECRET})
        self.assertEqual(oct((self.creds / "withings.json").stat().st_mode & 0o777), "0o600")
        self.assertEqual(oct(self.creds.stat().st_mode & 0o777), "0o700")
        self.assertNotEqual(self.connect()[1]["state"], query["state"], "every Connect gets its own state")

    def test_the_callback_trades_the_code_stores_the_token_starts_the_backfill_and_returns_to_the_page(self):
        _, query = self.connect()
        status, headers, _ = self.callback(query["state"])
        self.assertEqual((status, headers["location"]), (303, f"{ORIGIN}/withings/"))
        form = self.exchanges[0]["form"]
        self.assertEqual(self.exchanges[0]["url"], "https://wbsapi.withings.net/v2/oauth2")
        self.assertEqual({k: form[k] for k in ("action", "grant_type", "code", "client_id", "client_secret", "redirect_uri")},
                         {"action": "requesttoken", "grant_type": "authorization_code", "code": CODE, "client_id": CLIENT_ID,
                          "client_secret": CLIENT_SECRET, "redirect_uri": f"{ORIGIN}/withings/callback"})
        self.assertEqual(self.stored(), {"clientId": CLIENT_ID, "clientSecret": CLIENT_SECRET, "refreshToken": NEW})
        self.assertEqual(len(self.spawned), 1)
        self.assertEqual(self.spawned[0]["argv"][1:], [str(wc.HEALTH / "withings.py"), "sync"])
        self.assertEqual({k: self.spawned[0]["env"][k] for k in ("HUMANWARE_DATA_ROOT", oauth.CREDENTIALS_ENV, "HUMANWARE_TIME_ZONE")},
                         {k: self.env[k] for k in ("HUMANWARE_DATA_ROOT", oauth.CREDENTIALS_ENV, "HUMANWARE_TIME_ZONE")})
        status, _, page = self.request("GET", "/")
        self.assertIn("Withings is connected", page)
        self.assertIn("Disconnect", page)
        self.assertNotIn("client_secret", page)
        self.assertNotIn("Connect</button>", page)

    def test_a_state_works_once(self):
        _, query = self.connect()
        self.assertEqual(self.callback(query["state"])[0], 303)
        status, _, page = self.callback(query["state"])
        self.assertEqual(status, 400)
        self.assertIn("expired or was already used", page)
        self.assertEqual(len(self.exchanges), 1, "the replay never reached Withings")

    def test_a_state_expires_after_ten_minutes_and_an_unknown_one_is_turned_away(self):
        _, query = self.connect()
        self.now[0] += wc.STATE_SECONDS + 1
        status, _, page = self.callback(query["state"])
        self.assertEqual((status, "expired" in page), (400, True))
        _, query = self.connect()
        self.now[0] += wc.STATE_SECONDS - 1
        self.assertEqual(self.callback(query["state"])[0], 303, "still good just inside the window")
        self.assertEqual(self.callback("forged-state")[0], 400)
        self.assertEqual(self.request("GET", f"/callback?code={CODE}")[0], 400, "no state at all")
        self.assertEqual(len(self.exchanges), 1)

    def test_a_denied_sign_in_keeps_the_keys_and_spends_the_state(self):
        _, query = self.connect()
        status, _, page = self.request("GET", f"/callback?error=access_denied&state={query['state']}")
        self.assertEqual(status, 400)
        self.assertIn("keys are saved", page)
        self.assertEqual(self.exchanges, [])
        self.assertEqual(self.stored(), {"clientId": CLIENT_ID, "clientSecret": CLIENT_SECRET})

    def test_a_failed_exchange_says_so_keeps_the_keys_and_the_owner_can_retry_without_typing_them_again(self):
        _, query = self.connect()
        self.answer = {"status": 293, "error": f"invalid code {CODE} {CLIENT_SECRET}"}
        status, _, page = self.callback(query["state"])
        self.assertEqual(status, 502)
        self.assertIn("Withings did not accept the sign-in", page)
        self.assertIn("withings status 293", page)
        self.assertIn("tap Connect to try again", page)
        self.assertEqual(self.stored(), {"clientId": CLIENT_ID, "clientSecret": CLIENT_SECRET}, "keys kept, no token")
        self.assertEqual(self.spawned, [])
        self.assertIn("Keys are saved", page)
        self.assertNotIn(" required", page.split("<form")[1].split("</form>")[0], "the fields no longer have to be filled in")
        self.answer = TOKEN
        status, headers, _ = self.request("POST", "/connect", {"client_id": "", "client_secret": ""})
        self.assertEqual(status, 303)
        retry = dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(headers["location"]).query))
        self.assertEqual(retry["client_id"], CLIENT_ID)
        self.assertEqual(self.callback(retry["state"])[0], 303)
        self.assertEqual(self.stored()["refreshToken"], NEW)

    def test_a_transport_failure_is_reported_in_plain_words(self):
        _, query = self.connect()
        self.answer = oauth.ProviderError("wbsapi.withings.net: gave up after retries (URLError)")
        status, _, page = self.callback(query["state"])
        self.assertEqual(status, 502)
        self.assertIn("gave up after retries", page)

    def test_disconnect_deletes_the_file_and_the_page_goes_back_to_asking_for_keys(self):
        _, query = self.connect()
        self.callback(query["state"])
        self.assertTrue((self.creds / "withings.json").exists())
        status, _, page = self.request("POST", "/disconnect", {})
        self.assertEqual(status, 200)
        self.assertIn("Disconnected", page)
        self.assertFalse((self.creds / "withings.json").exists())
        _, _, page = self.request("GET", "/")
        self.assertIn("Connect Withings", page)
        self.assertNotIn("Disconnect", page)
        self.assertEqual(self.request("POST", "/disconnect", {})[0], 200, "disconnecting twice is fine")

    def test_new_keys_replace_the_old_file_and_drop_the_old_token(self):
        _, query = self.connect()
        self.callback(query["state"])
        self.connect("another-id-0123456789", "another-secret-0123456789")
        self.assertEqual(self.stored(), {"clientId": "another-id-0123456789", "clientSecret": "another-secret-0123456789"})

    def test_a_post_is_refused_unless_it_comes_from_the_private_origin(self):
        form = {"client_id": CLIENT_ID, "client_secret": CLIENT_SECRET}
        self.assertEqual(self.request("POST", "/connect", form, same_origin=False)[0], 403, "no Origin, no Referer")
        self.assertEqual(self.request("POST", "/connect", form, headers={"Origin": "https://evil.example"}, same_origin=False)[0], 403)
        self.assertEqual(self.request("POST", "/connect", form, headers={"Origin": "null"}, same_origin=False)[0], 403)
        self.assertEqual(self.request("POST", "/connect", form, headers={"Origin": ORIGIN + ".evil.example"}, same_origin=False)[0], 403)
        self.assertEqual(self.request("POST", "/connect", form, headers={"Referer": ORIGIN + ".evil.example/withings/"}, same_origin=False)[0], 403)
        self.assertEqual(self.request("POST", "/disconnect", {}, same_origin=False)[0], 403)
        self.assertFalse(self.creds.exists(), "a refused post saved nothing")
        self.assertEqual(self.request("POST", "/connect", form, headers={"Referer": ORIGIN + "/withings/"}, same_origin=False)[0], 303, "a Referer from the page will do")
        self.assertEqual(self.request("POST", "/connect", form, headers={"Origin": ORIGIN})[0], 303)

    def test_what_is_not_a_page_is_not_found_and_a_get_cannot_change_anything(self):
        self.assertEqual(self.request("GET", "/connect")[0], 404)
        self.assertEqual(self.request("GET", "/disconnect")[0], 404)
        self.assertEqual(self.request("POST", "/", {})[0], 404)
        self.assertEqual(self.request("GET", "/../etc/passwd")[0], 404)
        self.assertEqual(self.request("POST", "/connect", {"client_id": "x" * 5000})[0], 413)

    def test_a_malformed_or_missing_key_is_asked_for_again_and_saves_nothing(self):
        for form in ({"client_id": CLIENT_ID}, {"client_id": "", "client_secret": CLIENT_SECRET}, {"client_id": "short", "client_secret": "short"},
                     {"client_id": "has a space in it", "client_secret": CLIENT_SECRET}, {"client_id": "", "client_secret": ""}):
            status, _, page = self.request("POST", "/connect", form)
            self.assertEqual(status, 400, form)
            self.assertIn("Enter", page)
        self.assertFalse(self.creds.exists())
        self.assertEqual(self.app.pending, {})

    def test_the_connected_page_shows_the_last_sync_and_counts_and_refreshes_while_one_runs(self):
        _, query = self.connect()
        self.callback(query["state"])
        self.child = None
        self.app.child = Child()  # still running
        _, _, page = self.request("GET", "/")
        self.assertIn("Pulling your history", page)
        self.assertIn('http-equiv="refresh"', page)
        self.app.child = Child(1)
        _, _, page = self.request("GET", "/")
        self.assertIn("The first sync failed (exit 1)", page)
        self.assertNotIn("refresh", page.split("<title>")[0].replace("referrer", ""))
        # The sync the page started is the importer: run it for real against the fake transport and read the page again.
        status = oauth.cli(withings.Withings(), ["sync"], env=self.env, send=withings_fake(GROUPS), stdout=io.StringIO(), now=NOW)
        self.assertEqual(status, 0)
        self.app.child = Child(0)
        _, _, page = self.request("GET", "/")
        self.assertIn("Last sync: Mar 04, 2026, 08:00 PM.", page)
        self.assertIn("Last run: 6 read, 6 new, 0 updated, 0 unchanged, 1 skipped.", page)
        self.assertEqual(self.stored()["refreshToken"], "refresh-new-xyz", "the importer read the file the page wrote and rotated the token in it")

    def test_a_second_sync_is_not_started_while_one_runs(self):
        self.app.child = Child()
        self.app.start_sync()
        self.assertEqual(self.spawned, [])

    def test_a_credentials_file_that_cannot_be_read_can_be_deleted_from_the_page(self):
        self.creds.mkdir(mode=0o700, parents=True)
        (self.creds / "withings.json").write_text("{not json")
        _, _, page = self.request("GET", "/")
        self.assertIn("cannot be read", page)
        self.assertIn("Disconnect", page)
        self.assertEqual(self.request("POST", "/disconnect", {})[0], 200)
        self.assertFalse((self.creds / "withings.json").exists())

    def test_the_page_listens_on_loopback_only(self):
        with self.assertRaises(ValueError):
            wc.serve(self.app, "0.0.0.0", 0)
        self.assertEqual(self.server.server_address[0], "127.0.0.1")

    def test_no_response_log_or_file_holds_a_secret_a_token_or_the_code(self):
        _, query = self.connect()
        self.callback("wrong-state", code=CODE)
        self.callback(query["state"])
        self.request("GET", "/")
        self.answer = {"status": 293, "error": f"{CODE} {CLIENT_SECRET} {NEW}"}
        _, query = self.connect()
        self.callback(query["state"])
        self.request("POST", "/connect", {"client_id": CLIENT_ID, "client_secret": "bad " + CLIENT_SECRET})
        self.request("POST", "/disconnect", {}, same_origin=False)
        self.answer = TOKEN
        _, query = self.connect()
        self.callback(query["state"])
        self.request("GET", "/")
        self.request("POST", "/disconnect", {})
        everything = "\n".join(self.bodies + self.logs)
        for path in Path(self.tmp.name).rglob("*"):
            if path.is_file() and self.creds not in path.parents:
                everything += path.read_text(errors="replace")
        for value in HIDDEN:
            self.assertNotIn(value, everything)
        self.assertNotIn("code=", "\n".join(self.logs), "the callback's query never reaches the log")
        self.assertTrue(self.logs and all(line.split()[0] in ("GET", "POST", "error", "http:") for line in self.logs))

    def test_the_secret_only_leaves_in_the_one_request_that_trades_the_code(self):
        _, query = self.connect()
        self.callback(query["state"])
        self.assertEqual([e["url"] for e in self.exchanges if CLIENT_SECRET in json.dumps(e["form"])], ["https://wbsapi.withings.net/v2/oauth2"])


if __name__ == "__main__":
    unittest.main()
