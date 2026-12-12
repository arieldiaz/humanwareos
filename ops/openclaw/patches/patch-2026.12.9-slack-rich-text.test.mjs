import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { markdownToSlackRichTextBlocks, splitSlackChannelRoot } from "./slack-rich-text/markdown-to-rich-text.mjs";
import { stockCopy } from "./stock-openclaw.mjs";

const patchPath = fileURLToPath(new URL("./patch-2026.12.9-slack-rich-text.mjs", import.meta.url));
const bundles = { slack: [/^send-.*\.mjs$/] };
const apply = (env) => JSON.parse(execFileSync(process.execPath, [patchPath], { env, encoding: "utf8" }));
const sendBundle = (dir) => fs.readdirSync(dir).filter((name) => /^send-.*\.mjs$/.test(name)).map((name) => path.join(dir, name)).find((file) => fs.readFileSync(file, "utf8").includes("async function sendMessageSlack("));

// The stock sendMessageSlack from the patched bundle, run against a recording Slack transport.
function sendMessageSlack(source, posts) {
  const start = source.indexOf("async function sendMessageSlack(");
  const body = source.slice(start, source.indexOf("\n}\n", start) + 2);
  let ts = 1;
  const deps = {
    markdownToSlackRichTextBlocks, splitSlackChannelRoot,
    normalizeOptionalString: (value) => typeof value === "string" && value.trim() ? value.trim() : void 0,
    requireRuntimeConfig: (cfg) => cfg, resolveSlackAccount: () => ({ accountId: "a", config: {} }),
    parseRecipient: (to) => to.startsWith("user:") ? { kind: "user", id: to.slice(5) } : { kind: "channel", id: to.replace(/^channel:/, "") },
    parseEnterpriseEventRecipient: () => { throw new Error("unused"); },
    validateSlackBlocksArray: (blocks) => blocks,
    resolveSlackDelivery: ({ recipient }) => ({ client: {}, recipient, credential: "x" }),
    createSlackTokenCacheKey: () => "k", slackSendQueue: { enqueue: (_key, run) => run() },
    resolveChannelId: async (_client, recipient) => recipient.id,
    annotateSlackPostResult: (result) => result, hasSlackNativeDataBlock: () => false,
    resolveTextChunkLimit: () => 4000, SLACK_TEXT_LIMIT: 4000, buildSlackNativeDataDeliveryPlan: () => void 0,
    logVerbose: () => {}, buildSlackCompleteBlocksFallbackText: () => "", truncateSlackText: (text) => text,
    withSlackDeliveryMetadata: (metadata) => metadata, isSlackInvalidBlocksError: () => false,
    chunkTextForOutbound: (text) => [text], resolveTextChunksWithFallback: (text, chunks) => chunks.length ? chunks : [text],
    chunkSlackMrkdwnText: (text) => [text], resolveMarkdownTableMode: () => "code", resolveChunkMode: () => "length",
    chunkMarkdownTextWithMode: (text) => [text], markdownToSlackMrkdwnChunks: (markdown) => [markdown],
    uploadSlackFile: async () => "media-ts",
    createSlackSendResult: (messageId, channelId, kind, threadTs) => ({ messageId, channelId, kind, threadTs }),
    normalizeSlackThreadTsCandidate: (value) => value,
    postSlackMessageBestEffort: async (params) => {
      posts.push(params);
      return { identity: params.identity, comparisonText: params.text, response: { ts: `ts-${ts++}`, channel: params.channelId, ...params.threadTs ? { thread_ts: params.threadTs } : {} } };
    },
    resolvePostedMessageThreadTs: (response) => response.thread_ts,
    createSlackSendReceiptFromResults: (results) => results, enrichSlackWebApiError: (error) => error,
    recordSlackThreadParticipation: () => {},
  };
  const send = Function(...Object.keys(deps), `${body};return sendMessageSlack;`)(...Object.values(deps));
  return (to, message, options = {}) => send(to, message, { cfg: {}, ...options });
}

test("wires rich_text blocks and the channel-root split into the stock send idempotently", (t) => {
  const { env, slack } = stockCopy(t, bundles);
  assert.deepEqual(apply(env), { module: "openclaw-instance-rich-text.js", send: "patched" });
  const file = sendBundle(slack);
  const patched = fs.readFileSync(file, "utf8");
  assert.match(patched, /^import \{ markdownToSlackRichTextBlocks, splitSlackChannelRoot \} from "\.\/openclaw-instance-rich-text\.js";\n/);
  assert.ok(fs.existsSync(path.join(slack, "openclaw-instance-rich-text.js")));
  execFileSync(process.execPath, ["--check", file]);
  assert.deepEqual(apply(env), { module: "openclaw-instance-rich-text.js", send: "alreadyPatched" });
  assert.equal(fs.readFileSync(file, "utf8"), patched);
});

test("a multi-line channel post lands as a one-line root plus a threaded rich_text body", async (t) => {
  const { env, slack } = stockCopy(t, bundles);
  apply(env);
  const posts = [];
  const send = sendMessageSlack(fs.readFileSync(sendBundle(slack), "utf8"), posts);
  const message = "## Fix: thread shape\n\nDetails:\n- one\n- two";
  const result = await send("channel:C1", message);
  assert.equal(posts.length, 2);
  assert.equal(posts[0].text, "## Fix: thread shape");
  assert.equal(posts[0].threadTs, undefined);
  assert.equal(posts[0].blocks, undefined);
  assert.equal(posts[1].text, "Details:\n- one\n- two");
  assert.equal(posts[1].threadTs, "ts-1");
  assert.ok(posts[1].blocks?.length, "the body keeps rich_text blocks");
  assert.equal(result.messageId, "ts-1");
  assert.equal(result.threadTs, "ts-1");

  for (const [to, options, why] of [["channel:C1", { threadTs: "ts-root" }, "threaded sends"], ["user:U1", {}, "DMs"]]) {
    posts.length = 0;
    await send(to, message, options);
    assert.equal(posts.length, 1, `${why} are not split`);
    assert.equal(posts[0].threadTs, options.threadTs);
    assert.ok(posts[0].blocks?.length, `${why} still get rich_text`);
  }

  posts.length = 0;
  await send("channel:C1", message, { literalText: true });
  assert.equal(posts.length, 1, "literal sends are untouched");
  assert.equal(posts[0].blocks, undefined);
  assert.equal(posts[0].literalText, true);

  posts.length = 0;
  const single = await send("channel:C1", "Fix: one line");
  assert.equal(posts.length, 1);
  assert.equal(posts[0].threadTs, undefined);
  assert.equal(posts[0].blocks, undefined, "plain prose keeps stock mrkdwn text");
  assert.equal(single.messageId, "ts-6", "an unsplit send names its own message");
});
