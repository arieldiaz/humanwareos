import assert from "node:assert/strict";
import {execFileSync} from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import {fileURLToPath} from "node:url";
import {stockCopy} from "./stock-openclaw.mjs";

const patchPath = fileURLToPath(new URL("./patch-2026.12.9-slack-thread-title.mjs", import.meta.url));
const between = (source, start, end) => {
  const from = source.indexOf(start);
  assert.ok(from >= 0, `stock no longer contains ${start}`);
  return source.slice(from, source.indexOf(end, from) + end.length);
};

test("a room thread's Slack title is its first post on every reply", async (t) => {
  const {env, slack} = stockCopy(t, {slack: [/^(pipeline\.runtime|monitor|probe)-.*\.mjs$/]});
  const fileOf = (prefix) => path.join(slack, fs.readdirSync(slack).find((name) => name.startsWith(prefix)));
  const run = () => execFileSync(process.execPath, [patchPath], {env, stdio: "pipe"});
  run();
  const pipeline = fs.readFileSync(fileOf("pipeline.runtime-"), "utf8");
  execFileSync(process.execPath, ["--check", fileOf("pipeline.runtime-")]);
  run();
  assert.equal(fs.readFileSync(fileOf("pipeline.runtime-"), "utf8"), pipeline);

  // The patched title expressions, then the stock status writer and its title cache, over a fake Slack client.
  const prepare = Function("sessionEntry", "isRoomish", "isThreadReply", "threadStarter", "message",
    `return {isRoomish, ${between(pipeline, "sessionDisplayName: ", "sessionEntry?.displayName,")}};`);
  const titleOf = Function("prepared", `return {${between(pipeline, "title: prepared.sessionDisplayName", "ThreadLabel),")}}.title;`);
  const monitor = fs.readFileSync(fileOf("monitor-"), "utf8");
  const probe = fs.readFileSync(fileOf("probe-"), "utf8");
  const slackThread = () => {
    const thread = {title: "", renames: 0};
    const client = {apiCall: async (method, {title}) => {
      if (method === "agents.sessions.rename") { thread.title = title; thread.renames += 1; }
      return {ok: true, title: thread.title};
    }};
    const deps = {
      params: {app: {client}, botToken: "t"}, scopedKey: (key) => key, truncateUtf16Safe: (text, limit) => text.slice(0, limit),
      readLruMapEntry: (map, key) => map.get(key), writeLruMapEntry: (map, key, value) => map.set(key, value),
      logVerbose: assert.fail, formatSlackError: String, warn: String, defaultRuntime: {},
    };
    const update = Function(...Object.keys(deps), `const MISSING_STOP_SUBSCRIPTION = ""; let warnedMissingStopSubscription = false;
      ${between(probe, "async function setSlackSessionStatus(", "\n}\n")}${between(probe, "async function renameSlackSession(", "\n}\n")}
      ${between(monitor, "const sessionTitles = ", "\n\t};\n")}${between(monitor, "const updateSessionStatus = ", "\n\t};\n")}
      return updateSessionStatus;`)(...Object.values(deps));
    thread.turn = async ({displayName, reply = true, room = true, root, text = "a reply", label = "Slack thread #inbox: Voice"}) => {
      const prepared = {...prepare(displayName && {displayName}, room, reply, reply ? root : null, {text}), ctxPayload: {ThreadLabel: label}};
      await update({channelId: "C1", threadTs: "1.2", status: "processing", title: titleOf(prepared)});
      return thread.title;
    };
    return thread;
  };

  for (const author of [{userId: "UHUMAN"}, {userId: "UBOT", botId: "B1"}]) {
    const thread = slackThread();
    const root = {...author, text: "Voice input &amp; output;\n next steps"};
    assert.equal(await thread.turn({root}), "Voice input & output, next steps");
    // Core has since stored its room slug as the session's display name.
    assert.equal(await thread.turn({root, displayName: "slack:team-#inbox"}), "Voice input & output, next steps");
    assert.equal(thread.renames, 1);
  }
  assert.equal(await slackThread().turn({reply: false, text: "<@UBOT> *Plan* the <https://a.b|trip>"}), "Plan the trip");
  const unreadable = slackThread();
  assert.equal(await unreadable.turn({root: null, displayName: "slack:team-#inbox"}), "");
  assert.equal(unreadable.renames, 0);
  assert.equal(await slackThread().turn({room: false, displayName: "My DM"}), "My DM");

  fs.writeFileSync(fileOf("pipeline.runtime-"), pipeline.replace("sessionDisplayName:", "unexpected:"));
  assert.throws(run, /Expected one Slack thread title anchor/);
});
