import assert from "node:assert/strict";
import {test} from "node:test";
import {queueRootStatus} from "./slack-root-status.mjs";

test("queues the closed status for the root a scheduled job posted", async () => {
  const written = [];
  const dependencies = {append: async (path, line) => written.push([path, JSON.parse(line)]), makeDir: async () => {}};
  const reply = await queueRootStatus(["/data", "channel:c0ops", "1797178343.082939", "closed", "liv"], dependencies);
  assert.match(reply, /C0OPS 1797178343\.082939: closed/);
  const [[path, command]] = written;
  assert.equal(path, "/data/operations/slack-notion-sync/commands.jsonl");
  assert.deepEqual([command.channelId, command.messageTs, command.status, command.requestedBy], ["C0OPS", "1797178343.082939", "✅ Closed", "liv"]);
});

test("refuses a reply timestamp that is not a root, an unknown status, or a missing agent", async () => {
  for (const argv of [["/data", "C0OPS", "not-a-ts", "closed", "liv"], ["/data", "C0OPS", "1797178343.082939", "done", "liv"], ["/data", "C0OPS", "1797178343.082939", "closed"]])
    await assert.rejects(queueRootStatus(argv, {append: async () => assert.fail("nothing is queued"), makeDir: async () => {}}), /usage/);
});
