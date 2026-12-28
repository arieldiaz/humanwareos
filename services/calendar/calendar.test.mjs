import assert from "node:assert/strict";
import {mkdtempSync, readFileSync} from "node:fs";
import http from "node:http";
import {tmpdir} from "node:os";
import {DatabaseSync} from "node:sqlite";
import {join} from "node:path";
import test from "node:test";

const temporary = mkdtempSync(join(tmpdir(), "calendar-test-"));
process.env.CALENDAR_DATABASE = join(temporary, "calendar.sqlite3");
process.env.CALENDAR_SERVICE_ROOT = join(import.meta.dirname);
process.env.CALENDAR_INGEST_SECRET = "test-ingest-secret";
process.env.CALENDAR_PUBLIC_FEED_BASE = "https://cal.example.test/feed";
process.env.CALENDAR_BOT_DOMAIN = "bot.example.test";
process.env.CALENDAR_AGENT_ALLOWLIST = "agent:alpha,agent:beta";
process.env.CALENDAR_STYLESHEET_URL = "https://style.example.test/system.css";
process.env.CALENDAR_PUBLISHER_NAME = "Test Publisher";
process.env.CALENDAR_PUBLISHER_URL = "https://publisher.example.test/";
const {handler} = await import("./server.mjs");
const server = http.createServer(handler);
await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
const origin = `http://127.0.0.1:${server.address().port}`;
test.after(() => server.close());

async function tool(name, args, actor = "agent:beta", operationId = `${name}-${crypto.randomUUID()}`) {
  const response = await fetch(`${origin}/api/tools/${name}`, {method: "POST", headers: {"content-type": "application/json", "x-calendar-agent": actor}, body: JSON.stringify({operationId, args})});
  const result = await response.json();
  assert.equal(response.status, 200, result.error);
  return result;
}

test("agent creates a bot-owned calendar, event, and read-only feed", async () => {
  const calendar = await tool("calendar_create_calendar", {name: "Kids activities", ownerAddress: "kids@bot.example.test", members: [{email: "nadine@example.test"}], defaultForInbound: true, timeZone: "America/New_York", color: "#1a73e8", reason: "Start product testing"});
  assert.equal(calendar.managerAgents[0], "agent:beta");
  assert.equal(calendar.members[0].email, "nadine@example.test");
  const event = await tool("calendar_create_event", {calendarId: calendar.id, title: "Soccer", category: "Felix", color: "#34a853", start: {kind: "zoned", dateTime: "2026-09-23T17:00:00", timeZone: "America/New_York"}, end: {kind: "zoned", dateTime: "2026-09-23T18:30:00", timeZone: "America/New_York"}, reason: "Add practice"});
  assert.equal(event.revision, 1);
  const grant = await tool("calendar_create_feed", {calendarId: calendar.id, label: "Nadine", reason: "Share read-only feed"});
  const token = grant.url.match(/\/([^/]+)\.ics$/)[1];
  const feed = await fetch(`${origin}/feed/${token}.ics`);
  assert.equal(feed.status, 200);
  const ics = await feed.text();
  assert.match(ics, /X-WR-CALNAME:Kids activities/);
  assert.match(ics, /SUMMARY:Soccer/);
  assert.match(ics, /CATEGORIES:Felix/);
  assert.match(ics, /BEGIN:VTIMEZONE/);
});

test("an emailed invitation enters the default calendar and remains agent-readable", async () => {
  const calendar = (await tool("calendar_list_calendars", {ownerAddress: "kids@bot.example.test"}))[0];
  const calendarPayload = ["BEGIN:VCALENDAR", "METHOD:REQUEST", "BEGIN:VEVENT", "UID:school-1@example.test", "SEQUENCE:0", "ORGANIZER:mailto:school@example.test", "DTSTART:20260924T210000Z", "DTEND:20260924T220000Z", "SUMMARY:Back to school night", "END:VEVENT", "END:VCALENDAR"].join("\r\n");
  const response = await fetch(`${origin}/inbound/email`, {method: "POST", headers: {"content-type": "application/json", "x-calendar-ingest-secret": "test-ingest-secret"}, body: JSON.stringify({recipient: "kids@bot.example.test", messageId: "message-school-1", receivedAt: "2026-09-21T21:00:00Z", calendarPayload})});
  const result = await response.json();
  assert.equal(response.status, 200, result.error);
  assert.equal(result.calendarId, calendar.id);
  const replay = await fetch(`${origin}/inbound/email`, {method: "POST", headers: {"content-type": "application/json", "x-calendar-ingest-secret": "test-ingest-secret"}, body: JSON.stringify({recipient: "kids@bot.example.test", messageId: "message-school-1-forwarded-again", receivedAt: "2026-09-21T21:01:00Z", calendarPayload})});
  assert.equal(replay.status, 200);
  const events = await tool("calendar_list_events", {calendarId: calendar.id, from: "2026-09-01", to: "2026-10-01", includeCancelled: true});
  assert.equal(events.some((event) => event.title === "Back to school night"), true);
  assert.equal(events.find((event) => event.title === "Back to school night").revision, 1);
});

test("ordinary forwarded mail remains bounded inbox context for an agent", async () => {
  const response = await fetch(`${origin}/inbound/email`, {method: "POST", headers: {"content-type": "application/json", "x-calendar-ingest-secret": "test-ingest-secret"}, body: JSON.stringify({recipient: "kids@bot.example.test", messageId: "message-forward-1", receivedAt: "2026-09-21T21:05:00Z", subject: "Fall recital dates", replyTo: "school@example.test", textBody: "The recital is October 14 at 6pm."})});
  assert.equal(response.status, 200);
  const inbox = await tool("calendar_list_inbox", {recipient: "kids@bot.example.test", status: "pending"});
  assert.equal(inbox[0].subject, "Fall recital dates");
  assert.equal(inbox[0].textBody, "The recital is October 14 at 6pm.");
});

test("non-managing agents cannot read or mutate a calendar", async () => {
  const calendar = (await tool("calendar_list_calendars", {ownerAddress: "kids@bot.example.test"}))[0];
  const response = await fetch(`${origin}/api/tools/calendar_list_events`, {method: "POST", headers: {"content-type": "application/json", "x-calendar-agent": "agent:other"}, body: JSON.stringify({operationId: "denied", args: {calendarId: calendar.id, from: "2026-09-01", to: "2026-10-01"}})});
  assert.equal(response.status, 403);
});

const at = (dateTime) => ({kind: "zoned", dateTime, timeZone: "America/New_York"});
const source = {label: "School calendar", url: "https://school.example.test/calendar", published: "2026-09-01"};

async function sharedCalendar(name) {
  const calendar = await tool("calendar_create_calendar", {name, ownerAddress: `${crypto.randomUUID()}@bot.example.test`, timeZone: "America/New_York", reason: "Test share page"});
  const event = await tool("calendar_create_event", {calendarId: calendar.id, title: "Concert <b>night</b>", description: "Doors at 6.", start: at("2027-01-14T18:00:00"), end: at("2027-01-14T20:00:00"), sources: [source], reason: "Add event"});
  const grant = await tool("calendar_create_feed", {calendarId: calendar.id, label: "Page test", reason: "Share"});
  return {calendar, event, grant, token: grant.url.match(/\/([^/]+)\.ics$/)[1]};
}

test("sources round-trip through create, update and read, and a grant returns its page address", async () => {
  const {calendar, event, grant, token} = await sharedCalendar("Round trip");
  assert.deepEqual(event.sources, [source]);
  assert.equal(grant.pageUrl, `https://cal.example.test/round-trip/${token}`);
  const updated = await tool("calendar_update_event", {id: event.id, expectedRevision: 1, sources: [{label: "Newer", url: "https://school.example.test/new"}], reason: "Newer source"});
  assert.deepEqual(updated.sources, [{label: "Newer", url: "https://school.example.test/new", published: null}]);
  assert.deepEqual((await tool("calendar_read_event", {id: event.id})).sources, updated.sources);
  assert.deepEqual((await tool("calendar_list_events", {calendarId: calendar.id}))[0].sources, updated.sources);
  const kept = await tool("calendar_update_event", {id: event.id, expectedRevision: 2, title: "Renamed", reason: "Rename"});
  assert.deepEqual(kept.sources, updated.sources);
  const bad = await fetch(`${origin}/api/tools/calendar_update_event`, {method: "POST", headers: {"content-type": "application/json", "x-calendar-agent": "agent:beta"}, body: JSON.stringify({operationId: "bad-source", args: {id: event.id, expectedRevision: 3, sources: [{label: "x", url: "javascript:alert(1)"}], reason: "Bad"}})});
  assert.equal(bad.status, 400);
});

test("the page is the share link: 200 at its slug, redirect from a wrong slug, 404 for unknown or revoked tokens", async () => {
  const {token} = await sharedCalendar("Share Page");
  const page = await fetch(`${origin}/share-page/${token}`);
  assert.equal(page.status, 200);
  assert.match(page.headers.get("content-type"), /text\/html/);
  assert.equal(page.headers.get("referrer-policy"), "no-referrer");
  assert.equal(page.headers.get("x-robots-tag"), "noindex, nofollow");
  assert.match(page.headers.get("cache-control"), /^private/);
  assert.match(page.headers.get("content-security-policy"), /default-src 'none'.*style-src 'self' https:\/\/style\.example\.test/);
  const html = await page.text();
  assert.match(html, /<h1>Share Page<\/h1>/);
  assert.match(html, /webcal:\/\/cal\.example\.test\/feed\/[\w-]+\.ics/);
  assert.match(html, /href="https:\/\/style\.example\.test\/system\.css"/);
  assert.match(html, /Made by <a href="https:\/\/publisher\.example\.test\/">Test Publisher<\/a>/);
  assert.match(html, /Subscribe in Google Calendar/);
  assert.doesNotMatch(html, /<form|<script|<input/);
  const month = await (await fetch(`${origin}/share-page/${token}?month=2027-01`)).text();
  assert.match(month, /<h4>Concert &lt;b&gt;night&lt;\/b&gt;<\/h4>/);
  assert.match(month, /href="https:\/\/school\.example\.test\/calendar"/);
  assert.match(month, /<h2 id="roots">Sources<\/h2>/);

  const wrong = await fetch(`${origin}/something-else/${token}?month=2027-01`, {redirect: "manual"});
  assert.equal(wrong.status, 302);
  assert.equal(wrong.headers.get("location"), `/share-page/${token}?month=2027-01`);
  assert.equal(wrong.headers.get("referrer-policy"), "no-referrer");

  assert.equal((await fetch(`${origin}/share-page/${"A".repeat(43)}`)).status, 404);
  assert.equal((await fetch(`${origin}/something-else/${"A".repeat(43)}`, {redirect: "manual"})).status, 404);

  const database = new DatabaseSync(process.env.CALENDAR_DATABASE);
  const {createHash} = await import("node:crypto");
  database.prepare("UPDATE feed_grants SET revoked_at = ? WHERE token_hash = ?").run(new Date().toISOString(), createHash("sha256").update(token).digest("hex"));
  database.close();
  assert.equal((await fetch(`${origin}/share-page/${token}`)).status, 404);
  assert.equal((await fetch(`${origin}/feed/${token}.ics`)).status, 404);
});

test("reserved slugs never serve a page, and the page has no write route", async () => {
  const {token} = await sharedCalendar("Reserved");
  for (const slug of ["api", "feed", "inbound", "assets", "health"]) assert.equal((await fetch(`${origin}/${slug}/${token}`, {redirect: "manual"})).status, 404, slug);
  const named = await tool("calendar_create_calendar", {name: "API", ownerAddress: `${crypto.randomUUID()}@bot.example.test`, reason: "Reserved name"});
  const grant = await tool("calendar_create_feed", {calendarId: named.id, label: "x", reason: "x"});
  const apiToken = grant.url.match(/\/([^/]+)\.ics$/)[1];
  assert.equal(grant.pageUrl, `https://cal.example.test/api-calendar/${apiToken}`);
  assert.equal((await fetch(`${origin}/api-calendar/${apiToken}`)).status, 200);
  for (const method of ["POST", "PUT", "DELETE", "PATCH"]) assert.notEqual((await fetch(`${origin}/reserved/${token}`, {method, body: method === "DELETE" ? undefined : "{}"})).status, 200, method);
  assert.equal((await fetch(`${origin}/assets/page.css`)).status, 200);
  assert.equal((await fetch(`${origin}/page.css`)).status, 404);
});

test("the stylesheet for the page sets layout only: every color comes from a System Colors token", () => {
  const css = readFileSync(join(import.meta.dirname, "public/page.css"), "utf8");
  assert.doesNotMatch(css, /#[0-9a-f]{3,8}\b|rgba?\(|hsla?\(|oklch\(|!important/i);
  const colored = new Set(["color", "background", "background-color", "border", "border-left", "border-top", "border-bottom", "border-color", "border-left-color", "outline", "outline-color"]);
  const declarations = [...css.matchAll(/([a-z-]+)\s*:\s*([^;{}]+);/g)].filter(([, property]) => colored.has(property));
  assert.ok(declarations.length > 10);
  for (const [declaration, , value] of declarations) assert.ok(/var\(--[a-z-]+/.test(value) || /^(none|0)$/.test(value.trim()), declaration);
});

test("each grant's feed ends event descriptions with its own page link and keeps a stable validator", async () => {
  const {calendar, event, token} = await sharedCalendar("Feed Link");
  const second = await tool("calendar_create_feed", {calendarId: calendar.id, label: "Second", reason: "Second"});
  const secondToken = second.url.match(/\/([^/]+)\.ics$/)[1];
  const first = await fetch(`${origin}/feed/${token}.ics`);
  const ics = (await first.text()).replace(/\r\n /g, "");
  assert.ok(ics.includes(`DESCRIPTION:Doors at 6.\\n\\nDetails and sources: https://cal.example.test/feed-link/${token}?month=2027-01#event-${event.id}\r\n`));
  assert.doesNotMatch(ics, new RegExp(secondToken));
  const etag = first.headers.get("etag");
  assert.equal((await fetch(`${origin}/feed/${token}.ics`, {headers: {"if-none-match": etag}})).status, 304);
  assert.equal((await fetch(`${origin}/feed/${token}.ics`)).headers.get("etag"), etag);
  assert.notEqual((await fetch(`${origin}/feed/${secondToken}.ics`)).headers.get("etag"), etag);
  await tool("calendar_update_event", {id: event.id, expectedRevision: 1, title: "Changed", reason: "Change"});
  assert.notEqual((await fetch(`${origin}/feed/${token}.ics`)).headers.get("etag"), etag);
});
