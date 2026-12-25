import assert from "node:assert/strict";
import { mkdir, mkdtemp, readFile, readdir, symlink, writeFile } from "node:fs/promises";
import { execFile } from "node:child_process";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { promisify } from "node:util";
import test from "node:test";

import { Bridge } from "./bridge.mjs";
import { pendingSessions } from "./pending.mjs";

const run = promisify(execFile);
const CLIENT = { id: "muse", label: "Muse", workRoot: "working/integrations/muse", memoryProposalRoot: "evidence/memory/proposals/muse", artifactStageRoot: "working/integrations/muse/artifacts" };

async function door(clock) {
  const root = await mkdtemp(join(tmpdir(), "humanware-connect-sessions-"));
  return { root, bridge: new Bridge({ client: CLIENT, dataRoot: root, clock }) };
}

const turn = (operationId, extra = {}) => ({ operationId, conversationId: "long-chat", userText: `Q ${operationId}`, assistantText: `A ${operationId}`, ...extra });

test("a later month reuses the conversation's folder; a new conversation files under its own first month", async () => {
  let at = new Date("2026-10-31T23:59:00Z");
  const { root, bridge } = await door(() => at);
  const first = await bridge.recordTurn(turn("a"));
  at = new Date("2026-11-02T09:00:00Z");
  const second = await bridge.recordTurn(turn("b"));
  const fresh = await bridge.recordTurn(turn("c", { conversationId: "new-chat" }));

  assert.equal(second.session, first.session);
  assert.match(first.session, /^data:evidence\/sessions\/2026\/10\/muse-[0-9a-f]{16}$/);
  assert.match(fresh.session, /^data:evidence\/sessions\/2026\/11\/muse-[0-9a-f]{16}$/);
  assert.deepEqual(await readdir(join(root, "evidence/sessions/2026/11")), [fresh.session.split("/").at(-1)]);
  const session = JSON.parse(await readFile(join(root, first.session.slice(5), "session.json"), "utf8"));
  assert.deepEqual([session.startedAt, session.updatedAt], ["2026-10-31T23:59:00.000Z", "2026-11-02T09:00:00.000Z"]);
});

test("every write tool adds one line, and a replay after a crash adds only the missing one", async () => {
  const { root, bridge } = await door(() => new Date("2026-10-19T12:00:00Z"));
  const base = { conversationId: "c-1" };
  await bridge.recordTurn(turn("t", base));
  await bridge.saveWork({ ...base, operationId: "w", title: "Plan", content: "x" });
  await bridge.proposeMemory({ ...base, operationId: "m", subject: "A fact", facts: ["It is so."] });
  const staged = await bridge.stageArtifact({ ...base, operationId: "s", project: "demo", title: "Page", content: "x" });
  const transcript = join(root, staged.session.slice(5), "transcript.jsonl");
  const read = async () => (await readFile(transcript, "utf8")).trim().split("\n").map((line) => JSON.parse(line));

  const lines = await read();
  assert.deepEqual(lines.slice(2).map((line) => line.toolResults[0].name), ["save_work", "propose_memory", "stage_artifact"]);
  assert.match(lines[3].toolResults[0].text, /^A fact: data:evidence\/memory\/proposals\/muse\/muse-proposal-/);
  assert.equal(lines[4].toolResults[0].text, `Page: ${staged.location}`);

  // The operation's file exists but its line was lost: the replay restores it once.
  await writeFile(transcript, `${lines.slice(0, 4).map((line) => JSON.stringify(line)).join("\n")}\n`);
  const again = await bridge.stageArtifact({ ...base, operationId: "s", project: "demo", title: "Page", content: "x" });
  await bridge.stageArtifact({ ...base, operationId: "s", project: "demo", title: "Page", content: "x" });
  assert.equal(again.replay, true);
  assert.deepEqual((await read()).map((line) => line.seq), [0, 1, 2, 3, 4]);

  await assert.rejects(bridge.saveWork({ ...base, operationId: "w", title: "Plan", content: "changed" }), /different input/);
});

test("concurrent writes to one conversation each land once, in order", async () => {
  const { root, bridge } = await door(() => new Date("2026-10-19T12:00:00Z"));
  const results = await Promise.all(["a", "b", "c", "d"].map((id) => bridge.recordTurn(turn(id))));
  const transcript = await readFile(join(root, results[0].session.slice(5), "transcript.jsonl"), "utf8");
  const lines = transcript.trim().split("\n").map((line) => JSON.parse(line));
  assert.deepEqual(lines.map((line) => line.seq), [0, 1, 2, 3, 4, 5, 6, 7]);
  assert.equal(new Set(lines.map((line) => line.id)).size, 8);
});

test("pending lists only quiet connect sessions changed since the given time", async () => {
  let at = new Date("2026-10-19T10:00:00Z");
  const { root, bridge } = await door(() => at);
  const a = await bridge.recordTurn(turn("a", { conversationId: "one" }));
  at = new Date("2026-10-19T10:30:00Z");
  await bridge.recordTurn(turn("b", { conversationId: "two" }));
  await bridge.saveWork({ operationId: "w", conversationId: "two", title: "Plan", content: "x" });
  const slack = join(root, "evidence/sessions/2026/10/slack-C1-100.1");
  await mkdir(slack, { recursive: true });
  await writeFile(join(slack, "session.json"), JSON.stringify({ id: "slack:C1:100.1", updatedAt: "2026-10-19T10:31:00Z" }));

  const now = new Date("2026-10-19T10:32:00Z");
  const all = await pendingSessions({ dataRoot: root, now });
  assert.deepEqual(all.pending.map((item) => [item.session, item.source, item.lines]), [[a.session, "muse", 2], [all.pending[1].session, "muse", 3]]);
  assert.equal(all.newest, "2026-10-19T10:30:00.000Z");
  assert.deepEqual(Object.keys(all.pending[0]), ["session", "source", "startedAt", "updatedAt", "lines"]);

  const quiet = await pendingSessions({ dataRoot: root, quietSeconds: 600, now });
  assert.deepEqual(quiet.pending.map((item) => item.session), [a.session]);
  assert.equal(quiet.newest, "2026-10-19T10:00:00.000Z");

  const next = await pendingSessions({ dataRoot: root, since: quiet.newest, quietSeconds: 600, now });
  assert.deepEqual(next, { pending: [], newest: null });
  const later = await pendingSessions({ dataRoot: root, since: quiet.newest, quietSeconds: 600, now: new Date("2026-10-19T10:45:00Z") });
  assert.equal(later.pending.length, 1);
});

test("the command prints JSON and refuses a bad time", async () => {
  const { root, bridge } = await door(() => new Date("2026-10-19T10:00:00Z"));
  await bridge.recordTurn(turn("a"));
  const script = new URL("./pending.mjs", import.meta.url).pathname;
  const { stdout } = await run("node", [script, "--data-root", root, "--since", "2026-10-19T09:00:00Z", "--quiet-seconds", "60"]);
  assert.equal(JSON.parse(stdout).pending.length, 1);
  const current = join(await mkdtemp(join(tmpdir(), "connect-current-")), "current");
  await symlink(new URL(".", import.meta.url).pathname, current);
  const linked = await run("node", [join(current, "pending.mjs"), "--data-root", root]);
  assert.equal(JSON.parse(linked.stdout).pending.length, 1, "runs when started through a symlinked directory");
  await assert.rejects(run("node", [script, "--data-root", root, "--since", "yesterday"]), (error) => error.code === 2 && /ISO-8601/.test(error.stderr));
});
