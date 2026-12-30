import assert from "node:assert/strict";
import test from "node:test";
import {describeRepeat, expandEvents, localDay, startMonth, wallToInstant} from "./recurrence.js";
import {normalizeEvent} from "./model.js";

const NY = "America/New_York";
const zoned = (dateTime, timeZone = NY) => ({kind: "zoned", dateTime, timeZone});
let counter = 0;
function event(fields) {
  return normalizeEvent({calendarId: "c", title: "Event", ...fields}, {id: `e${++counter}`, uid: fields.uid ?? `u${counter}@test`});
}
const days = (items) => items.map((item) => item.startDay);

test("a weekly rule with BYDAY crosses a month and year boundary in the calendar zone", () => {
  const series = event({start: zoned("2026-12-30T09:00:00"), end: zoned("2026-12-30T10:00:00"), recurrence: ["RRULE:FREQ=WEEKLY;BYDAY=WE,FR"]});
  const found = expandEvents([series], {fromDay: "2026-12-28", toDay: "2027-01-10", timeZone: NY});
  assert.deepEqual(days(found), ["2026-12-30", "2027-01-01", "2027-01-06", "2027-01-08"]);
});

test("wall-clock time holds across a daylight saving change", () => {
  const series = event({start: zoned("2027-03-07T09:00:00"), end: zoned("2027-03-07T10:00:00"), recurrence: ["RRULE:FREQ=WEEKLY;COUNT=3"]});
  const found = expandEvents([series], {fromDay: "2027-03-01", toDay: "2027-03-31", timeZone: NY});
  assert.deepEqual(found.map((item) => new Date(item.startMs).toISOString()), ["2027-03-07T14:00:00.000Z", "2027-03-14T13:00:00.000Z", "2027-03-21T13:00:00.000Z"]);
  assert.deepEqual(days(found), ["2027-03-07", "2027-03-14", "2027-03-21"]);
});

test("a skipped hour moves forward and a repeated hour takes the first", () => {
  assert.equal(new Date(wallToInstant(Date.UTC(2027, 2, 14, 2, 30), NY)).toISOString(), "2027-03-14T07:30:00.000Z");
  assert.equal(new Date(wallToInstant(Date.UTC(2027, 10, 7, 1, 30), NY)).toISOString(), "2027-11-07T05:30:00.000Z");
});

test("COUNT, UNTIL, INTERVAL and EXDATE limit a series; an open series continues", () => {
  const start = zoned("2026-12-21T10:00:00"), end = zoned("2026-12-21T11:00:00");
  const range = {fromDay: "2026-12-01", toDay: "2027-06-30", timeZone: NY};
  assert.equal(expandEvents([event({start, end, recurrence: ["RRULE:FREQ=DAILY;COUNT=4"]})], range).length, 4);
  assert.deepEqual(days(expandEvents([event({start, end, recurrence: ["RRULE:FREQ=DAILY;UNTIL=20261223T235959Z"]})], range)), ["2026-12-21", "2026-12-22", "2026-12-23"]);
  assert.deepEqual(days(expandEvents([event({start, end, recurrence: ["RRULE:FREQ=WEEKLY;INTERVAL=2;COUNT=3"]})], range)), ["2026-12-21", "2027-01-04", "2027-01-18"]);
  assert.deepEqual(days(expandEvents([event({start, end, recurrence: ["RRULE:FREQ=DAILY;COUNT=3", "EXDATE:20261222T100000"]})], range)), ["2026-12-21", "2026-12-23"]);
  const open = expandEvents([event({start, end, recurrence: ["RRULE:FREQ=WEEKLY"]})], {fromDay: "2027-06-01", toDay: "2027-06-30", timeZone: NY});
  assert.deepEqual(days(open), ["2027-06-07", "2027-06-14", "2027-06-21", "2027-06-28"]);
});

test("a recurrence-id override replaces its occurrence and a cancelled one stays visible as cancelled", () => {
  const series = event({uid: "series@test", start: zoned("2026-12-21T10:00:00"), end: zoned("2026-12-21T11:00:00"), recurrence: ["RRULE:FREQ=DAILY;COUNT=3"]});
  const moved = event({uid: "series@test", recurrenceId: zoned("2026-12-22T10:00:00"), start: zoned("2026-12-22T15:00:00"), end: zoned("2026-12-22T16:00:00"), title: "Moved"});
  const first = event({uid: "series@test", recurrenceId: zoned("2026-12-21T10:00:00"), start: zoned("2026-12-21T10:00:00"), end: zoned("2026-12-21T11:00:00"), title: "Edited first", status: "cancelled"});
  const found = expandEvents([series, moved, first], {fromDay: "2026-12-20", toDay: "2026-12-31", timeZone: NY});
  assert.deepEqual(found.map((item) => [item.startDay, item.event.title, item.event.status]), [["2026-12-21", "Edited first", "cancelled"], ["2026-12-22", "Moved", "confirmed"], ["2026-12-23", "Event", "confirmed"]]);
});

test("all-day, overnight and other-zone events land on the right local days", () => {
  const holiday = event({start: {kind: "date", date: "2026-12-24"}, end: {kind: "date", date: "2026-12-27"}});
  const overnight = event({start: zoned("2026-12-31T22:00:00"), end: zoned("2027-01-01T01:00:00")});
  const tokyo = event({start: zoned("2027-01-05T08:00:00", "Asia/Tokyo"), end: zoned("2027-01-05T09:00:00", "Asia/Tokyo")});
  const utc = event({start: {kind: "utc", dateTime: "2027-01-06T03:00:00Z"}, end: {kind: "utc", dateTime: "2027-01-06T04:00:00Z"}});
  const found = expandEvents([holiday, overnight, tokyo, utc], {fromDay: "2026-12-01", toDay: "2027-01-31", timeZone: NY});
  const by = (target) => found.find((item) => item.event === target);
  assert.deepEqual([by(holiday).startDay, by(holiday).lastDay, by(holiday).allDay], ["2026-12-24", "2026-12-26", true]);
  assert.deepEqual([by(overnight).startDay, by(overnight).lastDay], ["2026-12-31", "2027-01-01"]);
  assert.equal(by(tokyo).startDay, "2027-01-04");
  assert.equal(by(utc).startDay, "2027-01-05");
  assert.equal(startMonth(tokyo, NY), "2027-01");
  assert.equal(startMonth(overnight, NY), "2026-12");
  assert.equal(localDay(Date.parse("2027-01-01T04:30:00Z"), NY), "2026-12-31");
});

test("unsupported frequencies show only the first occurrence and no rule is described", () => {
  const monthly = event({start: zoned("2026-12-21T10:00:00"), end: zoned("2026-12-21T11:00:00"), recurrence: ["RRULE:FREQ=MONTHLY"]});
  assert.equal(expandEvents([monthly], {fromDay: "2026-12-01", toDay: "2027-12-31", timeZone: NY}).length, 1);
  assert.equal(describeRepeat(monthly), null);
  assert.equal(describeRepeat(event({start: zoned("2026-12-21T10:00:00"), end: zoned("2026-12-21T11:00:00"), recurrence: ["RRULE:FREQ=WEEKLY;COUNT=8"]})), "Repeats weekly, 8 times");
});
