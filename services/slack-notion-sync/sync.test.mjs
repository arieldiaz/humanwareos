import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { execFileSync } from "node:child_process";
import { fileURLToPath, pathToFileURL } from "node:url";

import {
  buildRowFromRoot,
  discoverSlackRoots,
  effectiveStatusForThread,
  existingRowFromPage,
  isoFromSlackTs,
  isMainModule,
  isSlackMessageRoot,
  notionProperties,
  notionSelectOptionWriter,
  rootFingerprint,
  sessionStats,
  slackPermalink,
  statusFromRoot,
  statusesFromRoot,
  migratedStatusForThread,
  notionMigrationCommand,
  pendingStatusEvents,
  pendingStatusCommands,
  latestStatusCommands,
  statusCommandApplies,
  pendingSealCommands,
  recordSealStep,
  sealedRow,
  sealedSessionStats,
  hasUnprocessedStatusEvents,
  humanClaimedStatus,
  titleFromSlackText,
  validateInput,
  repairThreadTitle,
  writeManagedBotMode,
  writeManagedBotStatus,
} from "./sync.mjs";

test("only repair a managed bot’s own generated Slack session title", async () => {
  const bots = [{userId: "B", token: "bot"}];
  const writes = [];
  const repair = (title, user = "B", participants = ["B"], thread_ts = "1.2") => repairThreadTitle({
    channelId: "C123", channelName: "inbox",
    root: {type: "message", ts: "1.2", thread_ts, user, text: "Q &amp; A; next steps",
      agent_session: {title, agent_bot_user_ids: participants}},
  }, bots, async (...args) => writes.push(args));
  const key = "slack:channel:c123:thread:1.2";
  for (const title of [key, key.replaceAll(":", "_"), "slack_g-c123", "slack:team-#inbox", "slack_team-_inbox"]) {
    await repair(title);
    assert.deepEqual(writes.pop(), ["bot", "agents.sessions.rename", {channel_id: "C123", thread_ts: "1.2", title: "Q & A, next steps"}]);
  }
  for (const name of [undefined, "My title", "slack: notes", "slack_g-c999", key + "3", "slack:team-#other"]) await repair(name);
  await repair(key, "human");
  await repair(key, "B", ["other"]);
  await repair(key, "B", ["B"], "1.1");
  assert.deepEqual(writes, []);
});

test("renames OpenClaw's generated thread label to the first post, even on a human's root", async () => {
  const bots = [{userId: "B", token: "bot"}, {userId: "B2", token: "bot2"}];
  const writes = [];
  const repair = (title, {user = "human", participants = ["B"], channelName = "helm", text = "opus 5.6 thought"} = {}) => repairThreadTitle({
    channelId: "C123", channelName,
    root: {type: "message", ts: "1.2", thread_ts: "1.2", user, text, agent_session: {title, agent_bot_user_ids: participants}},
  }, bots, async (...args) => writes.push(args));
  for (const title of ["Slack thread #helm: opus 5.6 thought", "Slack thread _helm: opus 5.6 thought", "Slack thread #helm", "Slack thread #C123 (assistant root): opus"]) {
    await repair(title);
    assert.deepEqual(writes.pop(), ["bot", "agents.sessions.rename", {channel_id: "C123", thread_ts: "1.2", title: "opus 5.6 thought"}]);
  }
  await repair("Slack thread #helm: opus 5.6 thought", {user: "B2", participants: ["B", "B2"]});
  assert.equal(writes.pop()[0], "bot2");
  for (const title of ["opus 5.6 thought", "Slack thread notes", "Slack thread #other: opus 5.6 thought", "My Slack thread #helm: x"]) await repair(title);
  await repair("Slack thread #helm: opus 5.6 thought", {participants: ["other"]});
  await repair("Slack thread #helm: opus 5.6 thought", {text: " "});
  assert.deepEqual(writes, []);
});

test("recognizes a runtime entrypoint whose path contains spaces", () => {
  const entrypoint = "/Users/admin/Library/Application Support/HumanwareOS/sync.mjs";
  assert.equal(isMainModule(pathToFileURL(entrypoint).href, entrypoint), true);
  assert.equal(isMainModule(pathToFileURL(entrypoint).href, undefined), false);
});

test("recognizes an entrypoint reached through a symlinked runtime", () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "sync main "));
  const real = path.join(root, "runtime");
  fs.mkdirSync(real);
  const entrypoint = path.join(real, "sync.mjs");
  fs.writeFileSync(entrypoint, "");
  fs.symlinkSync(real, path.join(root, "current"));
  const moduleUrl = pathToFileURL(fs.realpathSync(entrypoint)).href;
  assert.equal(isMainModule(moduleUrl, path.join(root, "current", "sync.mjs")), true);
  fs.rmSync(root, { recursive: true, force: true });
});

test("builds a bounded title without Slack mentions or links", () => {
  assert.equal(
    titleFromSlackText("<@U123> Ship <https://example.com/spec|the spec> with https://example.com/raw *today*"),
    "Ship the spec with today",
  );
  assert.equal(titleFromSlackText("<@U123> <https://example.com>"), "Untitled Slack thread");
  assert.equal(titleFromSlackText("x".repeat(100)).length, 80);
});

test("discovers every message root across paginated member channels", async () => {
  const responses = new Map([
    ["auth.test:", { url: "https://workspace.slack.com/" }],
    ["conversations.list:", {
      channels: [
        { id: "C1", name: "work", is_member: true },
        { id: "C2", name: "outside", is_member: false },
      ],
      response_metadata: { next_cursor: "next" },
    }],
    ["conversations.list:next", {
      channels: [{ id: "C3", name: "private", is_member: true }],
      response_metadata: { next_cursor: "" },
    }],
    ["conversations.history:C1", {
      messages: [
        { ts: "2.0", text: "Second", reply_count: 0 },
        { ts: "1.0", text: "First", reply_count: 1 },
        { ts: "0.5", thread_ts: "1.0", text: "Reply" },
        { ts: "0.1", subtype: "channel_join", text: "joined" },
      ],
      response_metadata: { next_cursor: "" },
    }],
    ["conversations.history:C3", {
      messages: [{ ts: "3.0", subtype: "bot_message", text: "Bot root" }],
      response_metadata: { next_cursor: "" },
    }],
  ]);
  const calls = [];
  const fakeSlack = async (method, query = {}) => {
    calls.push([method, query]);
    const key = method === "conversations.list"
      ? `${method}:${query.cursor || ""}`
      : method === "conversations.history"
        ? `${method}:${query.channel}`
        : `${method}:`;
    return responses.get(key);
  };
  const result = await discoverSlackRoots(fakeSlack);
  assert.equal(result.channels, 2);
  assert.deepEqual(result.roots.map((item) => item.channelId), ["C1", "C1", "C3"]);
  assert.equal(result.roots[0].slackLink, "https://workspace.slack.com/archives/C1/p20");
  assert.equal(calls.find(([method]) => method === "conversations.list")[1].exclude_archived, "false");
  assert.equal(calls.some(([method, query]) => method === "conversations.history" && query.channel === "C2"), false);
});

test("classifies message roots and builds rows without session enrichment", () => {
  assert.equal(isSlackMessageRoot({ ts: "1.0", text: "hello" }), true);
  assert.equal(isSlackMessageRoot({ ts: "1.0", subtype: "bot_message", text: "hello" }), true);
  assert.equal(isSlackMessageRoot({ ts: "1.1", thread_ts: "1.0", text: "reply" }), false);
  assert.equal(isSlackMessageRoot({ ts: "1.0", subtype: "channel_join" }), false);
  assert.equal(slackPermalink("https://workspace.slack.com/", "C1", "1.002"), "https://workspace.slack.com/archives/C1/p1002");
  const discovered = {
    channelId: "C1",
    channelName: "work",
    slackLink: "https://workspace.slack.com/archives/C1/p1002",
    root: { ts: "1.002", text: "A root", reply_count: 0 },
  };
  const row = buildRowFromRoot(discovered, null, "2026-10-15T12:00:00Z");
  assert.equal(row.threadKey, "C1:1.002");
  assert.equal(row.sessionStats, null);
  assert.equal(row.sessionSummary, null);
  assert.equal(rootFingerprint("work", discovered.root), rootFingerprint("work", discovered.root));
  assert.notEqual(rootFingerprint("work", discovered.root), rootFingerprint("work", { ...discovered.root, reply_count: 1 }));
});

test("derives status only from configured human-held canonical reactions", () => {
  const actors = new Set(["UOWNER"]);
  assert.equal(statusFromRoot({ reactions: [{ name: "hand", users: ["UOWNER"] }] }, actors), "✋ Act");
  assert.equal(statusFromRoot({ reactions: [{ name: "raised_hand", users: ["UBOT"] }] }, actors), null);
  assert.equal(statusFromRoot({ reactions: [{ name: "eyes", users: ["UOWNER"] }] }, actors), null);
  assert.deepEqual(statusesFromRoot({ reactions: [
    { name: "raised_hand", users: ["UOWNER"] },
    { name: "white_check_mark", users: ["UOWNER"] },
  ] }, actors), ["raised_hand", "white_check_mark"]);
  assert.equal(statusFromRoot({ reactions: [
    { name: "raised_hand", users: ["UOWNER"] },
    { name: "white_check_mark", users: ["UOWNER"] },
  ] }, actors), null);
});

test("preserves a migrated status until the human claims the thread", () => {
  const actors = new Set(["UOWNER"]);
  const baseline = {"C1:1.0": "✋ Act"};
  assert.equal(migratedStatusForThread("C1:1.0", {reactions: []}, baseline, {}, actors), "✋ Act");
  assert.equal(migratedStatusForThread("C1:1.0", {
    reactions: [{name: "arrows_counterclockwise", users: ["UOWNER"]}],
  }, baseline, {}, actors), "🔄 Working");
  assert.equal(migratedStatusForThread("C1:1.0", {reactions: []}, baseline, {"C1:1.0": "claimed"}, actors), null);
});

test("leaves conflicting human statuses blank instead of falling back to migration", () => {
  const root = {reactions: [
    {name: "hand", users: ["UOWNER"]},
    {name: "calendar", users: ["UOWNER"]},
  ]};
  assert.equal(migratedStatusForThread("C1:1.0", root, {"C1:1.0": "✋ Act"}, {}, new Set(["UOWNER"])), null);
});

test("uses a managed bot status until a human claims the thread", () => {
  const root = {reactions: [{name: "calendar", users: ["UBOT"]}]};
  assert.equal(effectiveStatusForThread(
    "C1:1.0", root, {"C1:1.0": "✋ Act"}, {}, new Set(["UOWNER"]), new Set(["UBOT"]),
  ), "🗓️ Scheduled");
  const humanRoot = {reactions: [
    {name: "calendar", users: ["UBOT"]},
    {name: "white_check_mark", users: ["UOWNER"]},
  ]};
  assert.equal(effectiveStatusForThread(
    "C1:1.0", humanRoot, {"C1:1.0": "✋ Act"}, {}, new Set(["UOWNER"]), new Set(["UBOT"]),
  ), "✅ Closed");
});

test("a human removal clears status even while the fetched root still contains the bot reaction being removed", () => {
  const root = {reactions: [{name: "hand", users: ["UBOT"]}]};
  assert.equal(humanClaimedStatus(root, new Set(["UOWNER"])), null);
});

test("accepts Notion commands only for unclaimed migrated roots", () => {
  const baseline = {"C1:1.0": "✋ Act"};
  const observed = {projectedStatus: "✋ Act"};
  assert.deepEqual(notionMigrationCommand("C1:1.0", "✅ Closed", observed, baseline), {status: "✅ Closed"});
  assert.deepEqual(notionMigrationCommand("C1:1.0", null, observed, baseline), {status: null});
  assert.equal(notionMigrationCommand("C1:1.0", "✋ Act", observed, baseline), null);
  assert.equal(notionMigrationCommand("C1:1.0", "✅ Closed", observed, baseline, {"C1:1.0": "claimed"}), null);
  assert.equal(notionMigrationCommand("C2:2.0", "✅ Closed", observed, baseline), null);
  assert.equal(notionMigrationCommand("C1:1.0", "✅ Closed", observed, baseline, {}, {}, ["raised_hand"]), null);
});

test("replaces or clears only managed bot status reactions", async () => {
  const bots = [
    {name: "primary", token: "p", userId: "UP"},
    {name: "secondary", token: "s", userId: "US"},
  ];
  const root = {reactions: [
    {name: "hand", users: ["US"]},
    {name: "eyes", users: ["UP"]},
    {name: "white_check_mark", users: ["UOWNER"]},
  ]};
  const calls = [];
  const selected = await writeManagedBotStatus(root, "C1", "1.0", "🗓️ Scheduled", bots, null,
    async (token, method, query) => calls.push({token, method, query}));
  assert.equal(selected, "secondary");
  assert.deepEqual(calls, [
    {token: "s", method: "reactions.remove", query: {channel: "C1", timestamp: "1.0", name: "hand"}},
    {token: "s", method: "reactions.add", query: {channel: "C1", timestamp: "1.0", name: "calendar"}},
  ]);
  calls.length = 0;
  await writeManagedBotStatus(root, "C1", "1.0", null, bots, null,
    async (token, method, query) => calls.push({token, method, query}));
  assert.deepEqual(calls, [
    {token: "s", method: "reactions.remove", query: {channel: "C1", timestamp: "1.0", name: "hand"}},
  ]);

  calls.length = 0;
  const requested = await writeManagedBotStatus({reactions: []}, "C1", "1.0", "✋ Act", bots, "secondary",
    async (token, method, query) => calls.push({token, method, query}));
  assert.equal(requested, "secondary");
  assert.deepEqual(calls, [
    {token: "s", method: "reactions.add", query: {channel: "C1", timestamp: "1.0", name: "raised_hand"}},
  ]);
});

test("includes the effective migrated status in the workflow fingerprint", () => {
  const root = {ts: "1.0", text: "A root", reactions: []};
  assert.notEqual(rootFingerprint("work", root, "✋ Act"), rootFingerprint("work", root, null));
});

test("ignores social reactions in the workflow fingerprint", () => {
  const root = { ts: "1.0", text: "A root", reactions: [{ name: "butterfly", users: ["UOTHER"] }] };
  assert.equal(
    rootFingerprint("work", root),
    rootFingerprint("work", { ...root, reactions: [{ name: "chart_with_upwards_trend", users: ["UOTHER"] }] }),
  );
});

test("debounces and deduplicates structured status events by thread", () => {
  const first = {id: "a", observedAt: "2026-10-15T12:00:00Z", channelId: "C1", messageTs: "1.0", eventTs: "1.1"};
  const second = {...first, id: "b", observedAt: "2026-10-15T12:00:01Z", eventTs: "1.2"};
  const text = `${JSON.stringify(first)}\n${JSON.stringify(second)}\n`;
  assert.deepEqual(pendingStatusEvents(text, {processedEvents: {}}, new Date("2026-10-15T12:00:02Z")), []);
  const ready = pendingStatusEvents(text, {processedEvents: {a: "done"}}, new Date("2026-10-15T12:00:04Z"));
  assert.equal(ready.length, 1);
  assert.equal(ready[0].event.id, "b");
  assert.deepEqual(ready[0].ids, ["b"]);
  assert.equal(hasUnprocessedStatusEvents(text, {processedEvents: {a: "done"}}), true);
  assert.equal(hasUnprocessedStatusEvents(text, {processedEvents: {a: "done", b: "done"}}), false);
  assert.doesNotThrow(() => pendingStatusEvents(`${JSON.stringify(first)}\n{`, {processedEvents: {}}, new Date("2026-10-15T12:00:04Z")));
});

test("reads idempotent explicit bot status commands", () => {
  const first = {id: "a", channelId: "C1", messageTs: "1.0", status: "✋ Act"};
  const clear = {id: "b", channelId: "C2", messageTs: "2.0", status: null};
  const invalid = {id: "c", channelId: "C3", messageTs: "3.0", status: "Other"};
  const text = `${JSON.stringify(first)}\n${JSON.stringify(clear)}\n${JSON.stringify(invalid)}\n`;
  assert.deepEqual(pendingStatusCommands(text, {processedCommands: {a: "done"}}), [clear]);
  assert.doesNotThrow(() => pendingStatusCommands(`${JSON.stringify(first)}\n{`, {processedCommands: {}}));
});

test("a status the owner asked for holds until the thread's next run, decided from the journal alone", () => {
  const command = (id, status, extra = {}) => ({id, channelId: "C1", messageTs: "1.0", status, observedAt: "2026-12-11T16:12:00Z", ...extra});
  const now = new Date("2026-12-11T16:13:00Z");
  const pending = (commands, processed = []) => pendingStatusCommands(commands.map((line) => JSON.stringify(line)).join("\n"),
    {processedCommands: Object.fromEntries(processed.map((id) => [id, "done"]))}, now).map(({id}) => id);
  // The owner's Scheduled is already applied when the run that set it ends and queues Act.
  const thread = [command("run1:working", "🔄 Working"), command("hand", "🗓️ Scheduled", {hold: true}), command("run1:act", "✋ Act"),
    command("unschedule", "✋ Act", {when: "🗓️ Scheduled"})];
  assert.deepEqual(pending(thread, ["run1:working", "hand"]), [], "neither the run's end nor the scheduler moves a held root");
  assert.deepEqual(pending(thread), ["run1:working", "hand"]);
  const next = [...thread, command("run2:working", "🔄 Working"), command("run2:act", "✋ Act")];
  assert.deepEqual(pending(next, ["run1:working", "hand"]), ["run2:working", "run2:act"], "the next run takes the root back");
  assert.deepEqual(pending([...thread, command("again", "✋ Act", {hold: true})], ["run1:working", "hand"]), ["again"], "a newer owner request replaces the held one");
  assert.deepEqual(pending([command("hand", null, {hold: true}), command("closed", "✅ Closed"), command("late", "✋ Act")], ["hand"]), ["closed", "late"], "a close ends the hold");
  const expired = [command("hand", "🗓️ Scheduled", {hold: true, observedAt: "2026-12-04T16:12:59Z"}), command("run1:act", "✋ Act", {observedAt: "2026-12-04T16:13:30Z"})];
  assert.deepEqual(pending(expired), [], "an expired hold still holds what was queued behind it");
});

test("formats timestamps and session stats from primary sources", () => {
  assert.equal(isoFromSlackTs("1792071262.224389"), "2026-10-15T13:34:22.224Z");
  const messages = Array.from({ length: 42 }, (_, index) => ({ type: index % 2 ? "model.completed" : "prompt.submitted", runId: index < 20 ? "a" : "b" }));
  const stats = sessionStats(
    { runtimeMs: 4_800_000, spend: [{ exact: 0.84 }], events: [] },
    2,
    { details: messages },
  );
  assert.equal(stats, "2 sessions · 42 msgs · 1h 20m · $0.84");
  const estimated = sessionStats({ runtimeMs: 0, spend: [{ estimated: 1.5, currency: "USD" }, { unavailable: 2 }], events: [] }, 0);
  assert.equal(estimated, "1 session · 1 msg · <1m · $1.50 list-price equivalent");
});

test("preserves status changed while status is stable and updates it on transition", () => {
  const row = {
    title: "Thread", status: "✋ Act", slackLink: "https://slack.test/t", channel: "work",
    channelId: "C1", started: "2026-10-15T10:00:00Z", lastActivity: "2026-10-15T11:00:00Z",
    replies: 2, statusChanged: "2026-10-15T11:00:00Z", sessionStats: "1 session", sessionSummary: "https://os.test/s.md",
    threadKey: "C1:1.0",
  };
  const stable = notionProperties(row, { status: "✋ Act", statusChanged: "2026-10-15T10:30:00Z" }, "2026-10-15T12:00:00Z");
  assert.equal(stable["Status changed"].date.start, "2026-10-15T10:30:00Z");
  const changed = notionProperties(row, { status: "🔄 Working", statusChanged: "2026-10-15T10:30:00Z" }, "2026-10-15T12:00:00Z");
  assert.equal(changed["Status changed"].date.start, "2026-10-15T11:00:00Z");
});

test("reads the upsert key and prior status from a Notion page", () => {
  const row = existingRowFromPage({ id: "p1", properties: {
    "Thread key": { rich_text: [{ plain_text: "C1:1.0" }] },
    Status: { select: { name: "✅ Closed" } },
    "Status changed": { date: { start: "2026-10-15T12:00:00Z" } },
  } });
  assert.deepEqual(row, { pageId: "p1", threadKey: "C1:1.0", status: "✅ Closed", statusChanged: "2026-10-15T12:00:00Z" });
});

test("rejects stale projections", () => {
  assert.equal(validateInput({ generatedAt: "2026-10-15T12:00:00Z", sessions: [{ channelId: "C1", threadId: "1" }, {}] }, new Date("2026-10-15T12:01:00Z"), null).length, 1);
  assert.throws(() => validateInput({ generatedAt: "2026-10-15T10:00:00Z", sessions: [] }, new Date("2026-10-15T12:01:00Z"), null), /stale/);
  const quiet = { generatedAt: "2026-10-15T10:00:00Z", sessions: [] };
  assert.deepEqual(validateInput(quiet, new Date("2026-10-15T12:01:00Z"), Date.parse("2026-10-15T09:59:00Z")), [], "built after the last change: current, however old");
  assert.deepEqual(validateInput(quiet, new Date("2026-10-15T12:01:00Z"), Date.parse("2026-10-15T12:00:30Z")), [], "a change whose build is still running");
  assert.throws(() => validateInput(quiet, new Date("2026-10-15T12:01:00Z"), Date.parse("2026-10-15T10:00:01Z")), /stale/, "a change the builder never caught up with");
});

test("only the newest lifecycle command for a root is applied, and every older one is settled with it", () => {
  const command = (id, messageTs, status) => ({id, channelId: "C1", messageTs, status});
  const latest = latestStatusCommands([command("a", "1.0", "🔄 Working"), command("b", "2.0", "🔄 Working"), command("c", "1.0", "✋ Act")]);
  assert.deepEqual(latest.map(({threadKey, command, ids}) => [threadKey, command.status, ids]),
    [["C1:2.0", "🔄 Working", ["b"]], ["C1:1.0", "✋ Act", ["a", "c"]]]);
});

test("construction is the Waiting status for a human, a bot, and the Notion row", async () => {
  const human = new Set(["UH"]), bots = new Set(["UB"]);
  const root = (...reactions) => ({reactions: reactions.map(([name, ...users]) => ({name, users}))});
  const status = (r) => effectiveStatusForThread("C1:1.0", r, {}, {}, human, bots);
  assert.equal(status(root(["construction", "UH"])), "🚧 Waiting", "one human");
  assert.equal(status(root(["construction", "UH"], ["raised_hand", "UH"])), null, "many humans");
  assert.equal(status(root()), null, "no holder");
  assert.equal(status(root(["construction", "UB"])), "🚧 Waiting", "one bot");
  assert.equal(status(root(["construction", "UB"], ["calendar", "UB"])), null, "many bots");
  assert.equal(status(root(["raised_hand", "UB"], ["construction", "UB"], ["hand", "UB"])), null, "hand is raised_hand, so three bot statuses are two");
  assert.equal(status(root(["hand", "UB"])), "✋ Act", "hand is still normalized");
  assert.equal(status(root(["construction", "UB"], ["white_check_mark", "UH"])), "✅ Closed", "a human wins over a bot");
  const row = buildRowFromRoot({channelId: "C1", channelName: "work", slackLink: "l", root: {ts: "1.0", text: "x"}}, null, "2026-10-15T12:00:00Z", undefined, "🚧 Waiting");
  assert.deepEqual(notionProperties(row).Status, {select: {name: "🚧 Waiting"}});
  const calls = [];
  const callNotion = async (endpoint, options = {}) => {
    calls.push([endpoint, options.method ?? "GET", options.body]);
    return {properties: {Status: {select: {options: [{name: "✋ Act", color: "red"}]}}}};
  };
  const ensure = await notionSelectOptionWriter("Status", callNotion);
  await ensure("✋ Act");
  assert.equal(calls.length, 1, "an existing option is not written");
  await ensure("🚧 Waiting");
  assert.equal(calls.length, 2);
  assert.equal(calls[1][1], "PATCH");
  assert.deepEqual(calls[1][2], {properties: {Status: {select: {options: [{name: "✋ Act", color: "red"}, {name: "🚧 Waiting", color: "default"}]}}}});
});

test("a conditional command names one status or a list, and a journaled single string still applies", () => {
  const command = (id, status, when) => ({id, channelId: "C1", messageTs: "1.0", status, ...(when === undefined ? {} : {when})});
  const reduce = (...commands) => latestStatusCommands(commands).map(({command, ids}) => [command.status, command.when, ids]);
  const others = ["✋ Act", "🗓️ Scheduled"];
  assert.deepEqual(reduce(command("end", "🚧 Waiting"), command("unwait", "✋ Act", "🚧 Waiting")), [["✋ Act", undefined, ["end", "unwait"]]]);
  assert.deepEqual(reduce(command("end", "🗓️ Scheduled"), command("wait", "🚧 Waiting", others)), [["🚧 Waiting", undefined, ["end", "wait"]]]);
  assert.deepEqual(reduce(command("start", "🔄 Working"), command("wait", "🚧 Waiting", others)), [["🔄 Working", undefined, ["start", "wait"]]], "a working root drops it");
  const human = new Set(["UH"]), bots = new Set(["UB"]);
  const root = (...reactions) => ({reactions: reactions.map(([name, user]) => ({name, users: [user]}))});
  const wait = {status: "🚧 Waiting", when: ["✋ Act", "🗓️ Scheduled"]};
  assert.equal(statusCommandApplies(wait, root(["raised_hand", "UB"]), human, bots), true);
  assert.equal(statusCommandApplies(wait, root(["calendar", "UB"]), human, bots), true);
  assert.equal(statusCommandApplies(wait, root(["construction", "UB"]), human, bots), false);
  assert.equal(statusCommandApplies(wait, root(["arrows_counterclockwise", "UB"]), human, bots), false);
  assert.equal(statusCommandApplies(wait, root(), human, bots), false);
  assert.equal(statusCommandApplies(wait, root(["raised_hand", "UB"], ["white_check_mark", "UH"]), human, bots), false, "a human status blocks it");
  assert.equal(statusCommandApplies({status: "✋ Act", when: "🚧 Waiting"}, root(["construction", "UB"]), human, bots), true, "a legacy single string");
  assert.equal(statusCommandApplies({status: "✋ Act", when: "🚧 Waiting"}, root(["calendar", "UB"]), human, bots), false);
});

test("a human Waiting blocks bot commands", () => {
  const human = new Set(["UH"]), bots = new Set(["UB"]);
  const blocked = {reactions: [{name: "construction", users: ["UH"]}, {name: "raised_hand", users: ["UB"]}]};
  assert.equal(statusCommandApplies({status: "🗓️ Scheduled"}, blocked, human, bots), false);
  assert.equal(statusCommandApplies({status: "✋ Act", when: ["🚧 Waiting"]}, blocked, human, bots), false);
});

test("a hold survives the Act, Scheduled and Waiting commands queued behind it", () => {
  const command = (id, status, extra = {}) => JSON.stringify({id, channelId: "C1", messageTs: "1.0", status, observedAt: "2026-12-17T16:00:00Z", ...extra});
  const text = [command("hand", "🚧 Waiting", {hold: true}), command("end", "✋ Act"), command("wake", "🗓️ Scheduled"), command("gate", "🚧 Waiting")].join("\n") + "\n";
  assert.deepEqual(pendingStatusCommands(text, {}, new Date("2026-12-17T17:00:00Z")).map(({id}) => id), ["hand"]);
});

test("a conditional command queued behind a pending one does not discard it", () => {
  const command = (id, status, when) => ({id, channelId: "C1", messageTs: "1.0", status, ...(when === undefined ? {} : {when})});
  const reduce = (...commands) => latestStatusCommands(commands).map(({command, ids}) => [command.status, command.when, ids]);
  // A run ends and its one-shot wake is removed a moment later: the root must still leave Working.
  assert.deepEqual(reduce(command("end", "✋ Act"), command("unschedule", "✋ Act", "🗓️ Scheduled")), [["✋ Act", undefined, ["end", "unschedule"]]]);
  assert.deepEqual(reduce(command("end", "✋ Act"), command("schedule", "🗓️ Scheduled", "✋ Act")), [["🗓️ Scheduled", undefined, ["end", "schedule"]]]);
  assert.deepEqual(reduce(command("schedule", "🗓️ Scheduled", "✋ Act"), command("unschedule", "✋ Act", "🗓️ Scheduled")), [["✋ Act", "✋ Act", ["schedule", "unschedule"]]]);
  assert.deepEqual(reduce(command("unschedule", "✋ Act", "🗓️ Scheduled")), [["✋ Act", "🗓️ Scheduled", ["unschedule"]]], "alone, it is judged against the live root");
  assert.deepEqual(reduce(command("unschedule", "✋ Act", "🗓️ Scheduled"), command("start", "🔄 Working")), [["🔄 Working", undefined, ["unschedule", "start"]]]);
});

test("a bot status command never overrides a human status, and a conditional one needs the status it names", () => {
  const human = new Set(["UH"]), bots = new Set(["UB"]);
  const root = (...reactions) => ({reactions: reactions.map(([name, user]) => ({name, users: [user]}))});
  const act = {status: "✋ Act"};
  assert.equal(statusCommandApplies(act, root(), human, bots), true);
  assert.equal(statusCommandApplies(act, root(["arrows_counterclockwise", "UB"]), human, bots), true);
  assert.equal(statusCommandApplies(act, root(["white_check_mark", "UH"], ["arrows_counterclockwise", "UB"]), human, bots), false);
  const unschedule = {status: "✋ Act", when: "🗓️ Scheduled"};
  assert.equal(statusCommandApplies(unschedule, root(["calendar", "UB"]), human, bots), true);
  assert.equal(statusCommandApplies(unschedule, root(["arrows_counterclockwise", "UB"]), human, bots), false);
  assert.equal(statusCommandApplies(unschedule, root(), human, bots), false);
  assert.equal(statusCommandApplies({status: "🗓️ Scheduled", when: null}, root(), human, bots), true);
});

test("a command older than a week is never applied, so a forgotten id cannot replay it", () => {
  const now = new Date("2026-12-09T12:00:00Z");
  const status = (id, observedAt) => ({id, channelId: "C1", messageTs: "1.0", status: "✋ Act", observedAt});
  const text = [status("old", "2026-12-01T12:00:00Z"), status("new", "2026-12-08T12:00:00Z"),
    {...seal, id: "seal-command:old", observedAt: "2026-12-01T12:00:00Z"}, {...seal, observedAt: "2026-12-08T12:00:00Z"}].map((line) => JSON.stringify(line)).join("\n");
  assert.deepEqual(pendingStatusCommands(text, {}, now).map((command) => command.id), ["new"]);
  assert.deepEqual(pendingSealCommands(text, {}, now).map((command) => command.id), ["seal-command:c1"]);
});

const seal = {schemaVersion: 1, id: "seal-command:c1", kind: "seal", channelId: "C1", messageTs: "1790050400.000001",
  session: "slack:C1:1790050400.000001", closeId: "c1", folder: "/data/evidence/sessions/2026/09/slack-C1-1790050400.000001"};

test("a close queues one seal command that the status-command reader ignores", () => {
  const text = [JSON.stringify(seal), JSON.stringify({...seal, id: "seal-command:done"}), JSON.stringify({...seal, id: "seal-command:x", folder: undefined}),
    JSON.stringify({id: "status-command:1", channelId: "C1", messageTs: "1.0", status: "✅ Closed"}), "{torn"].join("\n");
  assert.deepEqual(pendingSealCommands(text, {processedCommands: {"seal-command:done": "t"}}).map((command) => command.id), ["seal-command:c1"]);
  assert.deepEqual(pendingStatusCommands(text.replace("\n{torn", ""), {}).map((command) => command.id), ["status-command:1"]);
});

test("the close entry is built from the sealed folder, not the session projection", () => {
  const folder = fs.mkdtempSync(path.join(os.tmpdir(), "sealed-"));
  fs.writeFileSync(path.join(folder, "session.json"), JSON.stringify({openclaw: {windows: [{}, {}]}}));
  fs.writeFileSync(path.join(folder, "usage.json"), JSON.stringify({totals: {input: 1200, output: 300, cacheRead: 500000, total: 501500}}));
  fs.writeFileSync(path.join(folder, "slack-thread.json"), JSON.stringify({messageCount: 3, messages: [{ts: "100.0"}, {ts: "160.0"}, {ts: "3700.0"}]}));
  assert.equal(sealedSessionStats(folder), "2 sessions · 3 msgs · 1h · 502k tokens");
  const discovered = {channelId: "C1", channelName: "ops", root: {ts: "1790050400.000001", text: "please fix", reply_count: 2}, slackLink: "https://x/archives/C1/p1"};
  const row = sealedRow(discovered, {...seal, folder}, "2026-09-21T12:00:00Z", "✅ Closed");
  assert.deepEqual([row.threadKey, row.status, row.sessionStats, row.title], ["C1:1790050400.000001", "✅ Closed", "2 sessions · 3 msgs · 1h · 502k tokens", "please fix"]);
  assert.match(row.sessionSummary, /\/[0-9a-f]{24}\.md$/);
  fs.rmSync(folder, {recursive: true, force: true});
});

test("step f records its page id in close.json through session_records.py", () => {
  const dataRoot = fs.mkdtempSync(path.join(os.tmpdir(), "seal-step-"));
  const script = fileURLToPath(new URL("../../ops/session-records/session_records.py", import.meta.url));
  const opened = JSON.parse(execFileSync("python3", [script, "--data-root", dataRoot, "seal", "--session", seal.session],
    {input: JSON.stringify({closeId: "c1", closedAt: "2026-09-21T12:00:00Z", steps: {summary: {text: "report"}}})}));
  recordSealStep(seal, {pageId: "page-1"}, {dataRoot});
  const close = JSON.parse(fs.readFileSync(path.join(opened.folder, "close.json"), "utf8"));
  assert.deepEqual([close.steps.notion.status, close.steps.notion.pageId], ["ok", "page-1"]);
  assert.throws(() => recordSealStep({...seal, closeId: undefined, session: "slack:C9:1.1"}, {pageId: "p"}, {dataRoot}), /seal needs a closeId/);
  fs.rmSync(dataRoot, {recursive: true, force: true});
});

const MODE_BOTS = [{name: "primary", userId: "UBOT", token: "p"}];
const MODE_HUMAN = new Set(["UOWNER"]);
async function modeWrites(reactions, preferredName = null, status) {
  const calls = [];
  await writeManagedBotMode({reactions}, "C1", "1.0", MODE_BOTS, MODE_HUMAN, preferredName, async (token, method, query) => calls.push([token, method, query.name]), status);
  return calls;
}

test("the bot projects ⚡ as the default mode once and never twice", async () => {
  assert.deepEqual(await modeWrites([]), [["p", "reactions.add", "zap"]]);
  assert.deepEqual(await modeWrites([{name: "zap", users: ["UBOT"]}]), []);
  assert.deepEqual(await modeWrites([{name: "arrows_counterclockwise", users: ["UBOT"]}]), [["p", "reactions.add", "zap"]]);
});

test("a human 🧠 wins: the bot removes only its own ⚡ and never the human's reaction", async () => {
  assert.deepEqual(await modeWrites([{name: "zap", users: ["UBOT"]}, {name: "brain", users: ["UOWNER"]}]), [["p", "reactions.remove", "zap"]]);
  assert.deepEqual(await modeWrites([{name: "brain", users: ["UOWNER"]}]), []);
  assert.deepEqual(await modeWrites([{name: "zap", users: ["UBOT", "UOWNER"]}]), []);
  assert.deepEqual(await modeWrites([{name: "zap", users: ["UOWNER"]}]), []);
});

test("when the human removes their mode the bot default returns", async () => {
  assert.deepEqual(await modeWrites([{name: "arrows_counterclockwise", users: ["UBOT"]}]), [["p", "reactions.add", "zap"]]);
  assert.deepEqual(await modeWrites([{name: "brain", users: ["UBOT"]}]), [["p", "reactions.remove", "brain"], ["p", "reactions.add", "zap"]]);
});

test("a closed root holds no bot mode, and the human's own is never touched", async () => {
  // Projected: the root snapshot still shows the status being replaced.
  assert.deepEqual(await modeWrites([{name: "zap", users: ["UBOT"]}, {name: "arrows_counterclockwise", users: ["UBOT"]}], null, "✅ Closed"), [["p", "reactions.remove", "zap"]]);
  assert.deepEqual(await modeWrites([], null, "✅ Closed"), []);
  assert.deepEqual(await modeWrites([{name: "zap", users: ["UBOT", "UOWNER"]}, {name: "brain", users: ["UOWNER"]}], null, "✅ Closed"), [["p", "reactions.remove", "zap"]]);
  // Read from the root: the human's status first, then the bot's.
  assert.deepEqual(await modeWrites([{name: "zap", users: ["UBOT"]}, {name: "white_check_mark", users: ["UOWNER"]}]), [["p", "reactions.remove", "zap"]]);
  assert.deepEqual(await modeWrites([{name: "white_check_mark", users: ["UBOT"]}]), []);
  assert.deepEqual(await modeWrites([{name: "white_check_mark", users: ["UBOT"]}, {name: "raised_hand", users: ["UOWNER"]}]), [["p", "reactions.add", "zap"]]);
  // A run after a soft close projects a status again, and the default returns with it.
  assert.deepEqual(await modeWrites([{name: "white_check_mark", users: ["UBOT"]}], null, "🔄 Working"), [["p", "reactions.add", "zap"]]);
});

test("a mode reaction from someone other than a configured human does not win", async () => {
  assert.deepEqual(await modeWrites([{name: "brain", users: ["UOTHER"]}]), [["p", "reactions.add", "zap"]]);
});

test("mode reactions never count as status and never change status derivation", () => {
  const human = new Set(["UOWNER"]), bots = new Set(["UBOT"]);
  const withMode = (reactions) => [...reactions, {name: "brain", users: ["UOWNER"]}, {name: "zap", users: ["UBOT", "UOWNER"]}];
  const cases = [
    [],
    [{name: "raised_hand", users: ["UOWNER"]}],
    [{name: "arrows_counterclockwise", users: ["UBOT"]}],
    [{name: "raised_hand", users: ["UOWNER"]}, {name: "construction", users: ["UOWNER"]}],
    [{name: "white_check_mark", users: ["UBOT"]}, {name: "calendar", users: ["UBOT"]}],
  ];
  for (const reactions of cases) {
    const plain = {reactions}, moded = {reactions: withMode(reactions)};
    assert.deepEqual(statusesFromRoot(moded, human), statusesFromRoot(plain, human));
    assert.deepEqual(statusesFromRoot(moded, bots), statusesFromRoot(plain, bots));
    assert.equal(effectiveStatusForThread("C1:1.0", moded, {}, {}, human, bots), effectiveStatusForThread("C1:1.0", plain, {}, {}, human, bots));
    assert.equal(rootFingerprint("work", moded, statusFromRoot(moded, human)), rootFingerprint("work", plain, statusFromRoot(plain, human)));
  }
  assert.equal(effectiveStatusForThread("C1:1.0", {reactions: withMode([])}, {}, {}, human, bots), null);
});

test("mode events are their own group beside status events and never replace one", () => {
  const status = {id: "s", observedAt: "2026-10-15T12:00:00Z", channelId: "C1", messageTs: "1.0", reaction: "raised_hand"};
  const mode = {id: "m", observedAt: "2026-10-15T12:00:01Z", channelId: "C1", messageTs: "1.0", reaction: "brain", kind: "mode"};
  const ready = pendingStatusEvents(`${JSON.stringify(status)}\n${JSON.stringify(mode)}\n`, {processedEvents: {}}, new Date("2026-10-15T12:00:09Z"));
  assert.deepEqual(ready.map(({threadKey, event}) => [threadKey, event.id]).sort(), [["C1:1.0", "m"], ["C1:1.0", "s"]]);
});
