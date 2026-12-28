// The read-only home page of one calendar: the share link behind a feed grant. Server-rendered,
// no scripts, no inline styles, no colors; every stored string is escaped.
import {dayKey, dayNumber, describeRepeat, expandEvents, localDay, weekday} from "./recurrence.js";

export const RESERVED_SLUGS = new Set(["api", "feed", "inbound", "assets", "health"]);
const UPCOMING_DAYS = 14;
const MONTH = /^(\d{4})-(0[1-9]|1[0-2])$/;

export function calendarSlug(name) {
  const slug = String(name).normalize("NFKD").replace(/[\u0300-\u036f]/g, "").toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-+|-+$/g, "").slice(0, 48).replace(/-+$/, "") || "calendar";
  return RESERVED_SLUGS.has(slug) ? `${slug}-calendar` : slug;
}

export function parseMonth(value) {
  const match = MONTH.exec(value ?? "");
  return match && Number(match[1]) >= 1970 && Number(match[1]) <= 2100 ? value : null;
}

const esc = (value) => String(value).replace(/[&<>"']/g, (c) => ({"&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;"})[c]);

/** Only web addresses become links; anything else stays text. */
function webLink(url) {
  try { const parsed = new URL(url); return ["http:", "https:"].includes(parsed.protocol) ? parsed.href : null; } catch { return null; }
}

const monthName = (key) => new Intl.DateTimeFormat("en-US", {month: "long", year: "numeric", timeZone: "UTC"}).format(new Date(`${key}-01T00:00:00Z`));
const dayName = (key) => new Intl.DateTimeFormat("en-US", {weekday: "long", month: "long", day: "numeric", timeZone: "UTC"}).format(new Date(`${key}T00:00:00Z`));
const dateName = (key) => new Intl.DateTimeFormat("en-US", {month: "short", day: "numeric", year: "numeric", timeZone: "UTC"}).format(new Date(`${key}T00:00:00Z`));
const shiftMonth = (key, delta) => { const date = new Date(`${key}-01T00:00:00Z`); date.setUTCMonth(date.getUTCMonth() + delta); return date.toISOString().slice(0, 7); };

function paragraphs(text) {
  return String(text).split(/\n{2,}/).map((part) => `<p>${esc(part.trim()).replace(/\n/g, "<br>")}</p>`).join("");
}

function sourceList(sources) {
  const items = (sources ?? []).map((source) => {
    const href = webLink(source.url);
    return `<li>${href ? `<a href="${esc(href)}" rel="noopener noreferrer">${esc(source.label)}</a>` : esc(source.label)}${source.published ? ` <span class="meta">${esc(dateName(source.published))}</span>` : ""}</li>`;
  });
  return items.length ? `<ul class="sources" aria-label="Sources">${items.join("")}</ul>` : "";
}

/**
 * A pure function of its arguments: no request, no clock but `now`. `pagePath` is the grant's page address,
 * `feedUrl` its feed, `publisher` an optional {name, url} for the closing line.
 */
export function renderCalendarPage({calendar, events, now = new Date(), month = null, pagePath, feedUrl, stylesheetUrl = "", layoutUrl = "/assets/page.css", brand = "", publisher = null}) {
  const zone = calendar.timeZone;
  const time = new Intl.DateTimeFormat("en-US", {hour: "numeric", minute: "2-digit", timeZone: zone});
  const today = localDay(now.getTime(), zone);
  const selected = parseMonth(month);
  const gridMonth = selected ?? today.slice(0, 7);
  const monthStart = `${gridMonth}-01`;
  const monthDays = new Date(Date.UTC(Number(gridMonth.slice(0, 4)), Number(gridMonth.slice(5)), 0)).getUTCDate();
  const monthEnd = `${gridMonth}-${String(monthDays).padStart(2, "0")}`;
  const agendaFrom = selected ? monthStart : today;
  const agendaTo = selected ? monthEnd : dayKey(dayNumber(today) + UPCOMING_DAYS);
  const fromDay = agendaFrom < monthStart ? agendaFrom : monthStart, toDay = agendaTo > monthEnd ? agendaTo : monthEnd;
  const occurrences = expandEvents(events, {fromDay, toDay, timeZone: zone});

  const onDay = new Map();
  for (const occurrence of occurrences) {
    for (let day = Math.max(dayNumber(occurrence.startDay), dayNumber(fromDay)); day <= Math.min(dayNumber(occurrence.lastDay), dayNumber(toDay)); day++) {
      const key = dayKey(day);
      if (!onDay.has(key)) onDay.set(key, []);
      onDay.get(key).push({occurrence, first: key === occurrence.startDay});
    }
  }

  const seen = new Set();
  const renderEntry = ({occurrence, first}, key) => {
    const {event} = occurrence;
    const last = key === occurrence.lastDay;
    const when = occurrence.allDay ? "All day"
      : first ? `${time.format(occurrence.startMs)} – ${last ? "" : `${dayName(occurrence.lastDay).split(",")[0]} `}${time.format(occurrence.endMs)}`
      : last ? `Until ${time.format(occurrence.endMs)}` : "All day";
    const again = seen.has(event.id);
    const id = again ? "" : ` id="event-${esc(event.id)}"`;
    seen.add(event.id);
    const state = event.status === "cancelled" ? `<span class="state cancelled"><span aria-hidden="true">✕</span> Cancelled</span>` : event.status === "tentative" ? `<span class="state tentative"><span aria-hidden="true">?</span> Tentative</span>` : "";
    const heading = `<p class="when">${esc(when)}</p>
<h4>${esc(event.title)}</h4>${state}
${event.location ? `<p class="where">${esc(event.location)}</p>` : ""}`;
    const classes = `event${event.status === "cancelled" ? " is-cancelled" : ""}${again ? " again" : ""}`;
    // A repeat shows the time and place only; its details sit on the first occurrence listed above.
    if (again) return `<li class="${classes}">\n${heading}<p class="meta"><a href="#event-${esc(event.id)}">Details above</a></p>\n</li>`;
    const notes = [event.category, describeRepeat(event)].filter(Boolean).map(esc).join(" · ");
    return `<li class="${classes}"${id}>
${heading}${notes ? `<p class="meta">${notes}</p>` : ""}
${event.description ? `<div class="description">${paragraphs(event.description)}</div>` : ""}${sourceList(event.sources)}
</li>`;
  };

  const agendaDays = [];
  for (let day = dayNumber(agendaFrom); day <= dayNumber(agendaTo); day++) {
    const key = dayKey(day);
    if (!onDay.has(key)) continue;
    agendaDays.push(`<section class="day" aria-labelledby="day-${key}"><h3 id="day-${key}"><time datetime="${key}">${esc(dayName(key))}</time>${key === today ? ` <span class="today">Today</span>` : ""}</h3><ul class="events">${onDay.get(key).map((entry) => renderEntry(entry, key)).join("")}</ul></section>`);
  }

  const first = dayNumber(monthStart);
  const lead = (weekday(first) + 1) % 7;
  const cells = [];
  for (let slot = 0; slot < Math.ceil((lead + monthDays) / 7) * 7; slot++) {
    const day = slot - lead + 1;
    if (day < 1 || day > monthDays) { cells.push(`<td class="out"></td>`); continue; }
    const key = dayKey(first + day - 1);
    const entries = onDay.get(key) ?? [];
    const shown = entries.slice(0, 3).map(({occurrence}) => `<li${occurrence.event.status === "cancelled" ? ` class="is-cancelled"` : ""}>${esc(occurrence.event.title)}</li>`);
    if (entries.length > 3) shown.push(`<li class="more">+${entries.length - 3} more</li>`);
    const number = entries.length && key >= agendaFrom && key <= agendaTo ? `<a class="num" href="#day-${key}">${day}</a>` : `<span class="num">${day}</span>`;
    cells.push(`<td class="${key === today ? "today" : "day"}"${key === today ? ` aria-current="date"` : ""}>${number}${entries.length ? `<ul>${shown.join("")}</ul><span class="count" role="img" aria-label="${entries.length} event${entries.length === 1 ? "" : "s"}">${entries.length}</span>` : ""}</td>`);
  }
  const rows = Array.from({length: cells.length / 7}, (_, index) => `<tr>${cells.slice(index * 7, index * 7 + 7).join("")}</tr>`);
  const previous = shiftMonth(gridMonth, -1), next = shiftMonth(gridMonth, 1);

  const distinct = new Map();
  for (const event of events) for (const source of event.sources ?? []) {
    const entry = distinct.get(source.url) ?? {...source, events: 0};
    entry.events += 1;
    distinct.set(source.url, entry);
  }
  const roots = [...distinct.values()].sort((a, b) => (b.published ?? "").localeCompare(a.published ?? "") || a.label.localeCompare(b.label));
  const changed = localDay(Math.max(Date.parse(calendar.updatedAt) || 0, ...events.map((event) => Date.parse(event.updatedAt) || 0)), zone);
  const sheet = webLink(stylesheetUrl);
  const webcal = feedUrl.replace(/^https?:/, "webcal:");
  const holds = calendar.description ? calendar.description.trim().replace(/([^.!?])$/, "$1.") : `Events for ${calendar.name}.`;
  const rootsLine = roots.length === 1 ? `Source: ${webLink(roots[0].url) ? `<a href="${esc(webLink(roots[0].url))}" rel="noopener noreferrer">${esc(roots[0].label)}</a>` : esc(roots[0].label)}`
    : roots.length ? `<a href="#sources">${roots.length} sources</a>` : "";
  const credit = publisher?.name ? `Made by ${webLink(publisher.url ?? "") ? `<a href="${esc(webLink(publisher.url))}">${esc(publisher.name)}</a>` : esc(publisher.name)}` : "";

  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="light dark">
<meta name="robots" content="noindex, nofollow">
<meta name="referrer" content="no-referrer">
<title>${esc(calendar.name)} · Calendar</title>
${sheet ? `<link rel="stylesheet" href="${esc(sheet)}">\n` : ""}<link rel="stylesheet" href="${esc(layoutUrl)}">
</head>
<body>
<header class="head">
<p class="kicker">${esc(brand ? `${brand} · Calendar` : "Calendar")}</p>
<h1>${esc(calendar.name)}</h1>
<p class="lede">${esc(holds)} Updates arrive automatically.</p>
<p class="subscribe"><a class="primary" href="${esc(webcal)}">Subscribe in Apple Calendar or Outlook</a></p>
<p><a href="${esc(`https://calendar.google.com/calendar/r?cid=${encodeURI(webcal)}`)}" rel="noopener noreferrer">Subscribe in Google Calendar</a></p>
<p class="meta">Or copy the feed address:</p>
<p><code class="feed">${esc(feedUrl)}</code></p>
</header>
<main>
<section class="month" aria-label="Month">
<nav class="months" aria-label="Month">
<a href="${esc(pagePath)}?month=${previous}" rel="prev"><span aria-hidden="true">←</span> ${esc(monthName(previous))}</a>
<h2>${esc(monthName(gridMonth))}</h2>
<a href="${esc(pagePath)}?month=${next}" rel="next">${esc(monthName(next))} <span aria-hidden="true">→</span></a>
${selected ? `<a class="today-link" href="${esc(pagePath)}">Today</a>` : ""}
</nav>
<table class="grid">
<caption class="sr">${esc(monthName(gridMonth))}</caption>
<thead><tr>${["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"].map((name) => `<th scope="col">${name}</th>`).join("")}</tr></thead>
<tbody>${rows.join("")}</tbody>
</table>
</section>
<section class="agenda" aria-labelledby="agenda">
<h2 id="agenda">${selected ? esc(monthName(gridMonth)) : "Upcoming"}</h2>
${agendaDays.join("\n") || `<p class="empty">No events ${selected ? "this month" : `in the next ${UPCOMING_DAYS} days`}.</p>`}
</section>
<section class="roots" id="sources" aria-labelledby="roots">
<h2 id="roots">Sources</h2>
${roots.length ? `<p class="meta">Where these events come from, newest first.</p>
<ul class="sources">${roots.map((root) => { const href = webLink(root.url); return `<li>${href ? `<a href="${esc(href)}" rel="noopener noreferrer">${esc(root.label)}</a>` : esc(root.label)} <span class="meta">${root.published ? `${esc(dateName(root.published))} · ` : ""}${root.events} event${root.events === 1 ? "" : "s"}</span></li>`; }).join("")}</ul>` : `<p class="empty">No sources are recorded for this calendar.</p>`}
</section>
</main>
<footer>
${rootsLine || credit ? `<p>${[rootsLine, credit].filter(Boolean).join(" · ")}</p>\n` : ""}<p class="meta">Read-only. Last changed ${esc(dateName(changed))}. Times are in ${esc(zone)}.</p>
</footer>
</body>
</html>
`;
}
