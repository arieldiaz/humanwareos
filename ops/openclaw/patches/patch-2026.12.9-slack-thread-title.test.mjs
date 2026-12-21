import assert from "node:assert/strict";
import {execFileSync} from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import {fileURLToPath} from "node:url";
import {stockCopy} from "./stock-openclaw.mjs";

test("Slack thread titles ignore generated routing and room names, not custom titles", t => {
  const {env, slack} = stockCopy(t, {slack: [/^pipeline\.runtime-.*\.mjs$/]});
  const script = fileURLToPath(new URL("./patch-2026.12.9-slack-thread-title.mjs", import.meta.url));
  const run = () => execFileSync(process.execPath, [script], {env, stdio: "pipe"});
  run();
  const file = path.join(slack, fs.readdirSync(slack)[0]);
  const patched = fs.readFileSync(file, "utf8");
  execFileSync(process.execPath, ["--check", file]);
  run();
  assert.equal(fs.readFileSync(file, "utf8"), patched);
  const expr = patched.split("sessionDisplayName: (")[1].split(",\n\t\tturn:")[0];
  const prepare = Function("sessionEntry", "isRoomish", "isThreadReply", "threadStarter", "ctx", "isSlackThreadAuthorCurrentBot", "return (" + expr);
  const title = (displayName, userId = "B", room = true, reply = true, text = "Voice input") =>
    prepare({displayName}, room, reply, {userId, text}, {botUserId: "B"}, ({identity, author}) => author.userId === identity.botUserId);
  const key = "slack:channel:c123:thread:123.45";
  assert.equal(title(key), "Voice input");
  assert.equal(title(key, "B", true, true, "Q &amp; A;\nnext steps"), "Q & A, next steps");
  assert.equal(title("slack:team-#inbox"), "Voice input");
  assert.equal(title("slack:g-c123"), "Voice input");
  assert.equal(title("slack: Roadmap"), "slack: Roadmap");
  assert.equal(title("Custom title"), "Custom title");
  assert.equal(title(key, "other"), undefined);
  assert.equal(title(key, "B", false), key);
  assert.equal(title(key, "B", true, false), key);
  fs.writeFileSync(file, patched.replace("sessionDisplayName:", "unexpected:"));
  assert.throws(run, /Unexpected Slack thread title pipeline/);
});
