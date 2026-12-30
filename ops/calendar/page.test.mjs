import assert from "node:assert/strict";
import test from "node:test";
import {normalizeCalendar} from "./calendar-model.js";
import {normalizeEvent} from "./model.js";
import {RESERVED_SLUGS, calendarSlug, parseMonth, renderCalendarPage} from "./page.js";

const NY = "America/New_York";
const calendar = normalizeCalendar({name: "Lakeridge", description: "Community events", ownerAddress: "liv@bot.example.test", timeZone: NY}, {id: "cal-1", now: "2026-12-27T12:00:00.000Z"});
const at = (dateTime) => ({kind: "zoned", dateTime, timeZone: NY});
let counter = 0;
const make = (fields) => normalizeEvent({calendarId: "cal-1", ...fields}, {id: `ev${++counter}`, now: "2026-12-28T12:00:00.000Z"});
const link = {label: "Lakeridge Link 12-25-26", url: "https://example.test/link-12-25.pdf", published: "2026-12-25"};
const older = {label: "Association email, Dec 11", url: "https://example.test/post/1", published: "2026-12-11"};
const render = (events, options = {}) => renderCalendarPage({calendar, events, now: new Date("2026-12-28T15:00:00Z"), pagePath: "/lakeridge/TOKEN", feedUrl: "https://cal.example.test/feed/TOKEN.ics", stylesheetUrl: "https://os.example.test/system.css", brand: "MyHumanware", publisher: {name: "Ariel Diaz", url: "https://www.example.test/"}, ...options});

const events = [
  make({title: "Trivia Night", location: "East Lodge", description: "Teams of six.\n\nBring snacks.", category: "Party", start: at("2026-12-28T18:00:00"), end: at("2026-12-28T20:00:00"), sources: [link, older]}),
  make({title: "Yoga", start: at("2026-12-12T09:30:00"), end: at("2026-12-12T10:30:00"), recurrence: ["RRULE:FREQ=WEEKLY;BYDAY=SA"], sources: [link]}),
  make({title: "Ski Swap", start: at("2027-01-02T10:00:00"), end: at("2027-01-02T12:00:00"), sources: [older]}),
  make({title: "Closed day", start: {kind: "date", date: "2026-12-29"}, end: {kind: "date", date: "2026-12-30"}, status: "cancelled"}),
];

test("the page shows the name, one Subscribe action, the feed address, the agenda for this week and every source once", () => {
  const html = render(events);
  assert.match(html, /<h1>Lakeridge<\/h1>/);
  assert.match(html, /<a class="primary" href="webcal:\/\/cal\.example\.test\/feed\/TOKEN\.ics">Subscribe in Apple Calendar or Outlook<\/a>/);
  assert.equal(html.match(/class="primary"/g).length, 1, "Google is a secondary link");
  assert.match(html, /<a href="https:\/\/calendar\.google\.com\/calendar\/r\?cid=webcal:\/\/cal\.example\.test\/feed\/TOKEN\.ics" rel="noopener noreferrer">Subscribe in Google Calendar<\/a>/);
  assert.match(html, /<p class="lede">Community events\. Updates arrive automatically\.<\/p>/);
  assert.match(html, /<code class="feed">https:\/\/cal\.example\.test\/feed\/TOKEN\.ics<\/code>/);
  assert.match(html, /<h2 id="agenda">Upcoming<\/h2>/);
  assert.match(html, /Monday, December 28<\/time> <span class="today">Today<\/span>/);
  assert.match(html, /6:00 PM – 8:00 PM/);
  assert.match(html, /<p>Teams of six\.<\/p><p>Bring snacks\.<\/p>/);
  assert.match(html, /<h4>Trivia Night<\/h4>/);
  assert.match(html, /Closed day/);
  assert.match(html, /✕<\/span> Cancelled/);
  assert.match(html, /Repeats weekly/);
  assert.match(html, /<link rel="stylesheet" href="https:\/\/os\.example\.test\/system\.css">/);
  assert.match(html, /<a href="#sources">2 sources<\/a> · Made by <a href="https:\/\/www\.example\.test\/">Ariel Diaz<\/a>/);
  const roots = html.slice(html.indexOf('id="roots"'));
  assert.ok(roots.indexOf("Lakeridge Link 12-25-26") < roots.indexOf("Association email, Dec 11"), "newest source first");
  assert.equal(roots.match(/link-12-25\.pdf/g).length, 1);
  assert.match(roots, /2 events/);
  assert.match(html, /<h4>Ski Swap<\/h4>/);
  assert.doesNotMatch(render([...events, make({title: "Spring Fair", start: at("2027-03-01T10:00:00"), end: at("2027-03-01T12:00:00")})]), /<h4>Spring Fair<\/h4>/, "beyond the next 14 days");
});

test("each event opens at an anchor and a repeat in the same list points back to it", () => {
  const html = render(events, {month: "2026-12"});
  const yoga = events[1];
  assert.equal(html.match(new RegExp(`id="event-${yoga.id}"`, "g")).length, 1);
  assert.match(html, new RegExp(`href="#event-${yoga.id}">Details above`));
});

test("browsing a month lists that month and links to its neighbours; bad months fall back", () => {
  const january = render(events, {month: "2027-01"});
  assert.match(january, /<h2 id="agenda">January 2027<\/h2>/);
  assert.match(january, /Ski Swap/);
  assert.match(january, /href="\/lakeridge\/TOKEN\?month=2026-12" rel="prev"/);
  assert.match(january, /href="\/lakeridge\/TOKEN\?month=2027-02" rel="next"/);
  assert.match(january, /class="today-link"/);
  assert.match(january, /<td class="day"><a class="num" href="#day-2027-01-02">2<\/a>/);
  assert.equal(january.match(/<tr><td/g).length, 6, "January 2027 starts on a Friday and spans six rows");
  const past = render(events, {month: "2026-11"});
  assert.match(past, /No events this month/);
  assert.match(render(events, {month: "2027-13"}), /<h2 id="agenda">Upcoming<\/h2>/);
  assert.match(render(events, {month: "x<script>"}), /<h2 id="agenda">Upcoming<\/h2>/);
  assert.equal(parseMonth("2027-01"), "2027-01");
  assert.equal(parseMonth("1969-12"), null);
});

test("today is marked in the grid without color alone", () => {
  const html = render(events);
  assert.match(html, /<td class="today" aria-current="date"><span class="num">28<\/span>|<td class="today" aria-current="date"><a class="num" href="#day-2026-12-28">28<\/a>/);
});

test("hostile stored strings are escaped and only web addresses become links", () => {
  const hostile = '<script>alert(1)</script>"><img src=x onerror=alert(2)>';
  const bad = {...events[0], title: hostile, description: hostile, location: hostile, category: hostile, sources: [
    {label: hostile, url: "javascript:alert(3)", published: null},
    {label: "data link", url: "data:text/html,<script>alert(4)</script>", published: null},
    {label: "ok", url: 'https://example.test/a"onmouseover="alert(5)', published: "2026-12-25"},
    {label: "unparseable", url: "not a url", published: null},
  ]};
  const named = {...calendar, name: hostile, description: hostile};
  const html = renderCalendarPage({calendar: named, events: [bad], now: new Date("2026-12-28T15:00:00Z"), pagePath: "/x/TOKEN", feedUrl: "https://cal.example.test/feed/TOKEN.ics", brand: hostile, publisher: {name: hostile, url: "javascript:alert(6)"}});
  assert.doesNotMatch(html, /<script|<img|javascript:|data:text/i);
  assert.doesNotMatch(html, /href="[^"]*" onmouseover/);
  assert.match(html, /&lt;script&gt;alert\(1\)&lt;\/script&gt;/);
  assert.match(html, /href="https:\/\/example\.test\/a%22onmouseover=%22alert\(5\)"/);
  assert.doesNotMatch(html, /style=/);
});

test("the page declares no color and carries no scripts", () => {
  const html = render(events);
  assert.doesNotMatch(html, /<script|style=|#[0-9a-f]{3,8}\b|rgb\(|hsl\(/i);
  assert.match(html, /<meta name="color-scheme" content="light dark">/);
  assert.match(html, /<meta name="robots" content="noindex, nofollow">/);
});

test("slugs are cosmetic and never collide with a service route", () => {
  assert.equal(calendarSlug("Lakeridge"), "lakeridge");
  assert.equal(calendarSlug("  Kids' Soccer & Café! "), "kids-soccer-cafe");
  assert.equal(calendarSlug("!!!"), "calendar");
  assert.ok(calendarSlug("x".repeat(100)).length <= 48);
  for (const name of RESERVED_SLUGS) assert.ok(!RESERVED_SLUGS.has(calendarSlug(name)), name);
  assert.equal(calendarSlug("API"), "api-calendar");
});

test("one root source is named and linked in the closing line; the page is a pure function of its inputs", () => {
  const single = render([events[2]]);
  assert.match(single, /<p>Source: <a href="https:\/\/example\.test\/post\/1" rel="noopener noreferrer">Association email, Dec 11<\/a> · Made by/);
  assert.equal(render(events), render(events));
  assert.doesNotMatch(render(events, {publisher: null}), /Made by/);
  assert.match(render(events, {layoutUrl: "/static/layout.css"}), /<link rel="stylesheet" href="\/static\/layout\.css">/);
  assert.match(renderCalendarPage({calendar: {...calendar, description: null}, events: [], now: new Date("2026-12-28T15:00:00Z"), pagePath: "/x/T", feedUrl: "https://h.example.test/feed/T.ics"}), /Events for Lakeridge\. Updates arrive automatically\./);
});

test("an empty calendar still renders", () => {
  const html = render([]);
  assert.match(html, /No events in the next 14 days/);
  assert.match(html, /No sources are recorded/);
});
