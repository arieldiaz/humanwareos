// Read-only expansion of stored events into dated occurrences, for human views.
// Supports RRULE FREQ=DAILY|WEEKLY with INTERVAL, COUNT, UNTIL and BYDAY, plus EXDATE and
// recurrence-id overrides. RDATE and every other frequency show the first occurrence only.
const DAY = 86400000;
const WEEKDAYS = ["MO", "TU", "WE", "TH", "FR", "SA", "SU"];
const formatters = new Map();

function formatter(timeZone) {
  if (!formatters.has(timeZone)) formatters.set(timeZone, new Intl.DateTimeFormat("en-US", {timeZone, hourCycle: "h23", year: "numeric", month: "numeric", day: "numeric", hour: "numeric", minute: "numeric", second: "numeric"}));
  return formatters.get(timeZone);
}

/** Wall-clock fields of an instant in a zone, as a UTC millisecond count of that wall time. */
function wallOf(ms, timeZone) {
  const part = Object.fromEntries(formatter(timeZone).formatToParts(new Date(ms)).map((item) => [item.type, Number(item.value)]));
  return Date.UTC(part.year, part.month - 1, part.day, part.hour, part.minute, part.second);
}

/** The instant at which a zone's clock shows the wall time. A skipped hour moves forward; a repeated hour takes the first. */
export function wallToInstant(wall, timeZone) {
  const candidates = [wall - (wallOf(wall - DAY, timeZone) - (wall - DAY)), wall - (wallOf(wall + DAY, timeZone) - (wall + DAY))].sort((a, b) => a - b);
  return candidates.find((instant) => wallOf(instant, timeZone) === wall) ?? candidates[1];
}

const pad = (value) => String(value).padStart(2, "0");
export const dayKey = (dayNumber) => new Date(dayNumber * DAY).toISOString().slice(0, 10);
export const dayNumber = (key) => Date.parse(`${key}T00:00:00Z`) / DAY;
export const localDay = (ms, timeZone) => dayKey(Math.floor(wallOf(ms, timeZone) / DAY));
export const weekday = (day) => (((day + 3) % 7) + 7) % 7;

function wallTime(boundary) {
  if (boundary.kind === "date") return Date.parse(`${boundary.date}T00:00:00Z`);
  return Date.parse(boundary.dateTime.replace(/Z$/, "") + (boundary.dateTime.includes(".") ? "" : ".000") + "Z");
}
const zoneOf = (boundary) => boundary.kind === "zoned" ? boundary.timeZone : "UTC";

function parseRule(lines) {
  const line = lines.find((item) => /^RRULE:/i.test(item));
  if (!line) return null;
  const rule = Object.fromEntries(line.slice(6).split(";").map((part) => part.split("=")).map(([name, value]) => [name.toUpperCase(), value ?? ""]));
  if (!["DAILY", "WEEKLY"].includes(rule.FREQ)) return null;
  return {
    freq: rule.FREQ, interval: Math.max(1, Number(rule.INTERVAL) || 1), count: rule.COUNT ? Number(rule.COUNT) : Infinity,
    until: rule.UNTIL ?? null, byDay: rule.BYDAY ? rule.BYDAY.split(",").map((item) => WEEKDAYS.indexOf(item.slice(-2).toUpperCase())).filter((index) => index >= 0).sort() : null,
  };
}

const basicWall = (value) => { const m = value.match(/^(\d{4})(\d{2})(\d{2})(?:T(\d{2})(\d{2})(\d{2}))?/); return m ? Date.UTC(+m[1], +m[2] - 1, +m[3], +(m[4] ?? 0), +(m[5] ?? 0), +(m[6] ?? 0)) : NaN; };
function instantOf(value, timeZone) { const wall = basicWall(value); return value.endsWith("Z") ? wall : wallToInstant(wall, timeZone); }

/** Wall-clock day numbers on which a rule fires, in order, from the first start. */
function* ruleDays(rule, firstDay, lastDay) {
  let produced = 0;
  const emit = (day) => produced++ < rule.count;
  if (!emit(firstDay)) return;
  yield firstDay;
  if (rule.freq === "DAILY") {
    for (let day = firstDay + rule.interval; day <= lastDay; day += rule.interval) {
      if (rule.byDay && !rule.byDay.includes(weekday(day))) continue;
      if (!emit(day)) return;
      yield day;
    }
    return;
  }
  const days = rule.byDay ?? [weekday(firstDay)];
  for (let week = firstDay - weekday(firstDay); week <= lastDay; week += 7 * rule.interval) {
    for (const index of days) {
      const day = week + index;
      if (day <= firstDay || day > lastDay) continue;
      if (!emit(day)) return;
      yield day;
    }
  }
}

function occurrenceOf(event, startWall, durationWall) {
  if (event.start.kind === "date") {
    const startDay = dayKey(startWall / DAY), endDay = dayKey((startWall + durationWall) / DAY);
    return {event, allDay: true, startMs: startWall, endMs: startWall + durationWall, startDay, lastDay: dayKey(dayNumber(endDay) - 1)};
  }
  const zone = zoneOf(event.start);
  const startMs = wallToInstant(startWall, zone), endMs = wallToInstant(startWall + durationWall, zone);
  return {event, allDay: false, startMs, endMs, startDay: null, lastDay: null};
}

/** Occurrences touching the local days [fromDay, toDay] (inclusive keys) in the calendar's zone, sorted by start. */
export function expandEvents(events, {fromDay, toDay, timeZone}) {
  const overridden = new Set(events.filter((event) => event.recurrenceId).map((event) => `${event.uid}|${occurrenceKey(event.recurrenceId)}`));
  const found = [];
  const limit = dayNumber(toDay) + 2;
  for (const event of events) {
    const zone = zoneOf(event.start);
    const firstWall = wallTime(event.start), durationWall = wallTime(event.end) - firstWall;
    const rule = event.recurrenceId ? null : parseRule(event.recurrence ?? []);
    const exdates = (event.recurrence ?? []).filter((item) => /^EXDATE/i.test(item)).flatMap((item) => item.slice(item.indexOf(":") + 1).split(","));
    const until = rule?.until ? instantOf(/^\d{8}$/.test(rule.until) ? `${rule.until}T235959` : rule.until, zone) : Infinity;
    const days = rule ? ruleDays(rule, Math.floor(firstWall / DAY), limit) : [Math.floor(firstWall / DAY)];
    for (const day of days) {
      const startWall = day * DAY + (firstWall % DAY);
      const item = occurrenceOf(event, startWall, durationWall);
      if (item.startMs > until) break;
      if (!event.recurrenceId && overridden.has(`${event.uid}|${item.allDay ? item.startDay : item.startMs}`)) continue;
      if (exdates.some((value) => (item.allDay ? basicWall(value) === startWall : instantOf(value, zone) === item.startMs))) continue;
      if (!item.allDay) { item.startDay = localDay(item.startMs, timeZone); item.lastDay = localDay(Math.max(item.endMs - 1, item.startMs), timeZone); }
      if (item.startDay <= toDay && item.lastDay >= fromDay) found.push(item);
    }
  }
  // All-day occurrences lead; the page groups by day, so this is all-day first within each day.
  return found.sort((a, b) => Number(!a.allDay) - Number(!b.allDay) || a.startMs - b.startMs || a.event.title.localeCompare(b.event.title));
}

const boundaryInstant = (boundary) => instantOf(boundary.dateTime.replace(/[-:]/g, "").replace(/\.\d+/, ""), zoneOf(boundary));
const occurrenceKey = (boundary) => boundary.kind === "date" ? boundary.date : boundaryInstant(boundary);

/** `YYYY-MM` of an event's first start in the calendar's zone. */
export function startMonth(event, timeZone) {
  return (event.start.kind === "date" ? event.start.date : localDay(boundaryInstant(event.start), timeZone)).slice(0, 7);
}

/** One line of text describing how an event repeats, or null. */
export function describeRepeat(event) {
  const rule = event.recurrenceId ? null : parseRule(event.recurrence ?? []);
  if (!rule) return null;
  const unit = rule.freq === "DAILY" ? "daily" : "weekly";
  return `Repeats ${rule.interval > 1 ? `every ${rule.interval} ${rule.freq === "DAILY" ? "days" : "weeks"}` : unit}${Number.isFinite(rule.count) ? `, ${rule.count} times` : ""}`;
}

export const monthKey = (year, month) => `${year}-${pad(month)}`;
