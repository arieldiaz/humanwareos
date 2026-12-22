import assert from "node:assert/strict";
import test from "node:test";
import {humanThreadMode, registerThreadMode, threadModeLine} from "./thread-mode.mjs";

const HUMAN = new Set(["UOWNER"]);
const SESSION = "agent:liv:slack:channel:c0root:thread:1790050400.000001";
const reaction = (name, ...users) => ({name, users});

test("a root without a human mode reaction is execution by default, whatever the bot holds", () => {
  assert.equal(humanThreadMode([], HUMAN), undefined);
  assert.equal(threadModeLine({reactions: []}, HUMAN), "Thread mode: execution (default)");
  assert.equal(threadModeLine({reactions: [reaction("zap", "UBOT")]}, HUMAN), "Thread mode: execution (default)");
  assert.equal(threadModeLine({}, HUMAN), "Thread mode: execution (default)");
});

test("a human brain overrides the default, and removing it restores the default", () => {
  const brainstorm = "Thread mode: brainstorm (set by the human on the root post)";
  assert.equal(threadModeLine({reactions: [reaction("zap", "UBOT"), reaction("brain", "UOWNER")]}, HUMAN), brainstorm);
  assert.equal(threadModeLine({reactions: [reaction("brain", "UOWNER", "UOTHER")]}, HUMAN), brainstorm);
  assert.equal(threadModeLine({reactions: [reaction("zap", "UBOT")]}, HUMAN), "Thread mode: execution (default)");
});

test("a human zap reads as execution set by the human", () => {
  assert.equal(threadModeLine({reactions: [reaction("zap", "UOWNER")]}, HUMAN), "Thread mode: execution (set by the human on the root post)");
});

test("a mode reaction from anyone but a configured human is ignored", () => {
  assert.equal(threadModeLine({reactions: [reaction("brain", "UOTHER", "UBOT")]}, HUMAN), "Thread mode: execution (default)");
  assert.equal(threadModeLine({reactions: [reaction("brain", "UOWNER")]}, new Set()), "Thread mode: execution (default)");
});

test("two different human modes are ambiguous: no line, no guess", () => {
  assert.equal(humanThreadMode([reaction("zap", "UOWNER"), reaction("brain", "UOWNER")], HUMAN), "ambiguous");
  assert.equal(threadModeLine({reactions: [reaction("zap", "UOWNER"), reaction("brain", "UOWNER")]}, HUMAN), undefined);
});

test("status reactions never change the mode", () => {
  const statuses = ["arrows_counterclockwise", "raised_hand", "hand", "calendar", "construction", "white_check_mark"].map(name => reaction(name, "UOWNER", "UBOT"));
  assert.equal(threadModeLine({reactions: statuses}, HUMAN), "Thread mode: execution (default)");
  assert.equal(threadModeLine({reactions: [...statuses, reaction("brain", "UOWNER")]}, HUMAN), "Thread mode: brainstorm (set by the human on the root post)");
});

function register({readRoot, timeoutMs, humanStatusActors = ["UOWNER"]}) {
  const hooks = new Map();
  registerThreadMode({pluginConfig: {humanStatusActors}, on: (name, fn) => hooks.set(name, fn)}, {isExcludedChannel: channel => channel === "CGUEST", readRoot, timeoutMs});
  assert.deepEqual([...hooks.keys()], ["before_prompt_build"]);
  return hooks.get("before_prompt_build");
}

test("each Slack thread turn appends one mode line read from its root", async () => {
  const reads = [];
  const hook = register({readRoot: async (route, account) => { reads.push([route, account]); return {ts: route.threadId, reactions: [reaction("brain", "UOWNER")]}; }});
  const result = await hook({prompt: "hi"}, {sessionKey: SESSION});
  assert.deepEqual(result, {appendContext: "Thread mode: brainstorm (set by the human on the root post)"});
  assert.deepEqual(reads, [[{channel: "C0ROOT", threadId: "1790050400.000001"}, "liv"]]);
  const plain = register({readRoot: async () => ({reactions: []})});
  assert.deepEqual(await plain({}, {sessionKey: SESSION}), {appendContext: "Thread mode: execution (default)"});
});

test("a turn outside a Slack thread or in an excluded channel is untouched", async () => {
  const hook = register({readRoot: async () => assert.fail("no read")});
  assert.equal(await hook({}, {sessionKey: "agent:liv:main"}), undefined);
  assert.equal(await hook({}, {sessionKey: "agent:liv:cron:nightly"}), undefined);
  assert.equal(await hook({}, {sessionKey: "agent:liv:slack:channel:cguest:thread:1790050400.000001"}), undefined);
  assert.equal(await hook({}, {}), undefined);
});

test("a Slack error, a missing root, or a timeout says nothing and never fails the turn", async () => {
  assert.equal(await register({readRoot: async () => { throw new Error("slack conversations.replies failed: ratelimited"); }})({}, {sessionKey: SESSION}), undefined);
  assert.equal(await register({readRoot: async () => undefined})({}, {sessionKey: SESSION}), undefined);
  assert.equal(await register({readRoot: () => new Promise(() => {}), timeoutMs: 5})({}, {sessionKey: SESSION}), undefined);
});
