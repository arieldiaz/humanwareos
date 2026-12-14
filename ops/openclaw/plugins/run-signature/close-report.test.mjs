import assert from "node:assert/strict";
import { mkdtemp, readFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";

import {
  slackMrkdwn,
  formatCloseReport,
  loadPullRequests,
  measureSlackThread,
  recordSessionClose,
  usageLine,
  workerLines,
} from "./close-report.mjs";

const messages = [
  { ts: "100.000000", text: "please fix this", user: "U1" },
  { ts: "160.000000", text: "fixed and verified", bot_id: "B1" },
];

test("measures Slack thread activity without estimates", () => {
  assert.deepEqual(measureSlackThread(messages), {
    elapsed: "1 min (0.0 h)",
    elapsedSeconds: 60,
    pullRequests: [],
    totalMessages: 2,
    humanMessages: 1,
    agentMessages: 1,
    humanWords: 3,
    agentWords: 3,
  });
});

const FABLE = {amount: 334.12, reports: 120, unavailable: 0,
  tokens: {cacheRead: 275839762, cacheWrite: 0, cacheWrite1h: 20327998, input: 1154, output: 541469, total: 296710383}};

test("the close report leads with the agent's summary, then tokens with API cost, code and what is still open", () => {
  const stats = measureSlackThread([...messages, { ts: "200.000000", bot_id: "B1", text: "opened <https://github.com/o/r/pull/142|PR>" }]);
  assert.deepEqual(stats.pullRequests, ["https://github.com/o/r/pull/142"]);
  const text = formatCloseReport({ stats, usage: FABLE, summary: "Asked to fix the build; fixed it in one pull request.", followUps: ["merge after review", "watch the deploy"],
    pullRequests: [{url: stats.pullRequests[0], number: 142, state: "OPEN", additions: 62, deletions: 140, changedFiles: 2}] });
  assert.equal(text, [
    "**Session closed** · 2m · 3 msgs",
    "Asked to fix the build; fixed it in one pull request.",
    "- Tokens: 296.2M in (93% cached) · 541k out · $334.12 API list-price equivalent",
    "- Code: [PR #142](https://github.com/o/r/pull/142) · open · +62/−140 · 2 files",
    "- Follow-up: merge after review; watch the deploy",
  ].join("\n"));
  assert.doesNotMatch(formatCloseReport({ stats, usage: FABLE, summary: "Done." }), /Follow-up/, "no line when nothing is open");
});

test("unpriced reports are counted, and missing usage is never printed as zero", () => {
  assert.equal(usageLine({...FABLE, amount: 12.5, reports: 4, unavailable: 1, tokens: {input: 100, cacheWrite1h: 900, output: 5, total: 1005}}),
    "- Tokens: 1k in (0% cached) · 5 out · $12.50 API list-price equivalent; 1 of 4 usage reports unpriced");
  assert.equal(usageLine({amount: null, reports: 1, unavailable: 1, tokens: {input: 10, output: 1, total: 11}}), "- Tokens: 10 in (0% cached) · 1 out · price unavailable");
  for (const usage of [undefined, {error: "OSError: no ledger"}, {amount: null, reports: 0, unavailable: 0, tokens: {}}])
    assert.equal(usageLine(usage), "- Tokens: usage unavailable");
  assert.match(formatCloseReport({}), /^\*\*Session closed\*\*\n- Tokens: usage unavailable$/);
  assert.equal(slackMrkdwn("**Session closed** · 2m\n- Code: [PR #142](https://github.com/o/r/pull/142) · open"), "*Session closed* · 2m\n• Code: <https://github.com/o/r/pull/142|PR #142> · open");
});

test("each worker run prints one line, and what the ledger did not observe is never printed as zero", () => {
  const workers = [
    {runId: "w1", purpose: "repo-scout", model: "claude-cli/claude-sonnet-5-5", harness: "openclaw", local: false, status: "ok", durationMs: 240000, tokens: 120400, amount: 0.314},
    {runId: "w2", purpose: "document-extract", model: "ollama/qwen3-coder:30b", harness: "openclaw", local: true, status: "ok", durationMs: 12000, tokens: 1000, amount: 0},
    {runId: "w3", model: "openrouter/google/gemini-4-neon", local: false, status: "error", durationMs: 400, tokens: null, amount: null},
    {runId: "w4", purpose: "review", model: null, harness: "openclaw", local: false, status: null, durationMs: null, tokens: 5550000, amount: 7},
  ];
  assert.deepEqual(workerLines(workers), [
    "- Worker: repo-scout · claude-sonnet-5-5 · openclaw · hosted · ok · 4m · 120k tok · $0.31",
    "- Worker: document-extract · qwen3-coder:30b · openclaw · local · ok · 12s · 1k tok",
    "- Worker: purpose unavailable · gemini-4-neon · harness unavailable · hosted · error · 1s · tokens unavailable · price unavailable",
    "- Worker: review · model unavailable · openclaw · hosted · not finished · 5.5M tok · $7.00",
  ]);
  assert.deepEqual(workerLines(workers, 2).slice(2), ["- Workers: 2 more on the session page"]);
  for (const none of [undefined, null, [], {error: "OSError"}]) assert.deepEqual(workerLines(none), []);
  assert.equal(formatCloseReport({usage: {...FABLE, workers: workers.slice(1, 2)}}).split("\n")[2], "- Worker: document-extract · qwen3-coder:30b · openclaw · local · ok · 12s · 1k tok");
});

test("records one idempotent completion event", async () => {
  const dataRoot = await mkdtemp(join(tmpdir(), "close-report-"));
  const params = {
    dataRoot,
    channel: "C1",
    thread: "100.000000",
    agent: "liv",
    operationId: "C1:100.000000:close:200.000000",
    summary: "Done.",
    followUps: ["watch the deploy"],
    stats: measureSlackThread(messages),
    usage: undefined,
    now: new Date("2026-08-25T20:00:00Z"),
  };
  const first = await recordSessionClose(params);
  await recordSessionClose(params);
  const events = await readFile(join(dataRoot, "evidence", "sessions", "events", "2026-08-25.jsonl"), "utf8");
  assert.equal(events.trim().split("\n").length, 1);
  assert.deepEqual([first.summary, first.details.followUps], ["Done.", ["watch the deploy"]], "the ledger carries the agent's summary and what it left open");
});

test("pull request details degrade to a link when gh is unavailable", async () => {
  const url = "https://github.com/o/r/pull/7";
  assert.deepEqual(await loadPullRequests([url], async () => { throw new Error("no gh"); }), [{url, number: 7}]);
  assert.deepEqual(await loadPullRequests([url], async () => ({stdout: '{"number":7,"state":"MERGED","additions":1,"deletions":2,"changedFiles":1}'})),
    [{url, number: 7, state: "MERGED", additions: 1, deletions: 2, changedFiles: 1}]);
});
