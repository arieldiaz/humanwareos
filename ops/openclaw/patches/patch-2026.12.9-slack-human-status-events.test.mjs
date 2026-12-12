import assert from "node:assert/strict";
import {execFileSync} from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import {fileURLToPath} from "node:url";
import {stockCopy} from "./stock-openclaw.mjs";

const patchPath = fileURLToPath(new URL("./patch-2026.12.9-slack-human-status-events.mjs", import.meta.url));
const BRIDGE = Symbol.for("humanware.slackReactionEvent");

// The stock reaction registration from the patched monitor bundle, run with stubbed imports.
function reactionHandler(monitorSource, calls) {
  const start = monitorSource.indexOf("function registerSlackCommonEvents(params) {");
  const body = monitorSource.slice(start, monitorSource.indexOf("\n}\n", start) + 2);
  const deps = {
    registerSlackMessageEvents: () => {}, registerSlackMemberEvents: () => {}, registerSlackChannelEvents: () => {}, registerSlackInteractionEvents: () => {},
    resolveSlackMonitorEventScope: () => void 0,
    authorizeAndResolveSlackSystemEventContext: async () => ({channelLabel: "#c", route: {}}),
    enqueueRoutedSystemEvent: (text) => calls.enqueued.push(text),
    danger: String, formatErrorMessage: String, normalizeStringEntriesLower: (value) => value ?? [], allowListMatches: () => true,
  };
  const register = Function(...Object.keys(deps), `${body};return registerSlackCommonEvents;`)(...Object.values(deps));
  const handlers = {};
  const runtimeContext = {reactionMode: "all"};
  register({ctx: {app: {event: (name, handler) => { handlers[name] = handler; }}, shouldDropMismatchedSlackEvent: () => false, readRuntimeContext: async () => runtimeContext, resolveUserName: async () => ({}), runtime: {error: (message) => calls.errors.push(message)}}, trackEvent: () => calls.tracked++});
  return (event) => handlers.reaction_added({event, body: {event_id: "Ev1"}, context: {}, client: {}});
}

test("offers stock reaction events to the bridge before prose notifications", async (t) => {
  const {env, slack} = stockCopy(t, {slack: [/^monitor-.*\.mjs$/]});
  execFileSync(process.execPath, [patchPath], {env, stdio: "pipe"});
  const [monitor] = fs.readdirSync(slack);
  const patched = fs.readFileSync(path.join(slack, monitor), "utf8");
  execFileSync(process.execPath, ["--check", path.join(slack, monitor)]);
  const event = {type: "reaction_added", user: "U1", reaction: "eyes", item: {type: "message", channel: "C1", ts: "1.0"}, item_user: "U2", event_ts: "2.0"};
  const calls = {enqueued: [], errors: [], tracked: 0};
  const offered = [];
  t.after(() => { delete globalThis[BRIDGE]; });
  globalThis[BRIDGE] = async (payload) => { offered.push(payload); return payload.event.reaction === "eyes"; };
  const react = reactionHandler(patched, calls);
  await react(event);
  assert.deepEqual(offered, [{event, action: "added", eventScope: undefined, eventId: "Ev1"}]);
  assert.deepEqual(calls, {enqueued: [], errors: [], tracked: 1});
  await react({...event, reaction: "tada"});
  assert.equal(calls.enqueued.length, 1, "a nonclaimed reaction keeps the stock prose notification");
  delete globalThis[BRIDGE];
  await react(event);
  assert.equal(calls.enqueued.length, 2);
  execFileSync(process.execPath, [patchPath], {env, stdio: "pipe"});
  assert.equal(fs.readFileSync(path.join(slack, monitor), "utf8"), patched);
});
