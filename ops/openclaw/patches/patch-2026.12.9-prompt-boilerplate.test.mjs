import assert from "node:assert/strict";
import {execFileSync} from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import {fileURLToPath} from "node:url";
import {stockCopy} from "./stock-openclaw.mjs";

const patchPath = fileURLToPath(new URL("./patch-2026.12.9-prompt-boilerplate.mjs", import.meta.url));
const bundles = {core: [/^prompt-session-context-.*\.mjs$/, /^source-reply-delivery-mode-.*\.mjs$/], slack: [/^channel-.*\.mjs$/]};
const read = (dir) => Object.fromEntries(fs.readdirSync(dir).map((name) => [name, fs.readFileSync(path.join(dir, name), "utf8")]));

// The stock group-chat context from the patched core bundle, run with stubbed imports.
function groupChatContext(source) {
  const start = source.indexOf("function buildGroupChatContext(e){");
  const body = source.slice(start, source.indexOf("function buildDirectChatContext", start));
  const deps = {resolveProviderLabel: () => "Slack", normalizeOptionalLowercaseString: (value) => value?.toLowerCase(), normalizeChatChannelId: (value) => value, getLoadedChannelPluginForRead: () => void 0, silentReplyGuidance: "SILENT"};
  const build = Function(...Object.keys(deps), `${body};return buildGroupChatContext;`)(...Object.values(deps));
  return build({sessionCtx: {Provider: "slack", ChatType: "channel"}});
}

// The core bundle's reply-delivery guidance, run with stubbed imports: the automatic-delivery
// variant, then the one where the message tool owns the visible reply.
const deliveryBundle = (dir) => Object.entries(read(dir)).find(([, source]) => source.includes("function buildHarnessVisibleReplyGuidance"));
function deliveryGuidance(dir) {
  const source = deliveryBundle(dir)[1];
  const start = source.indexOf("function messageToolOwnsVisibleReply(e){");
  const build = Function("hasMessageToolSourceConversation", `${source.slice(start, source.indexOf("export{", start))};return buildHarnessVisibleReplyGuidance;`)(() => true);
  return [build({messageToolAvailable: true}), build({messageToolAvailable: true, sourceReplyDeliveryMode: "message_tool_only"})];
}
const humanOnly = "only for something the human must do while this run continues; never for progress.";

test("rewrites the stock group-chat, Slack format and progress-send hints idempotently", (t) => {
  const {env, core, slack} = stockCopy(t, bundles);
  const stockCore = Object.values(read(core)).find((source) => source.includes("function buildGroupChatContext"));
  assert.match(groupChatContext(stockCore), /mostly lurk/);
  const [stockAutomatic, stockToolOwned] = deliveryGuidance(core);
  assert.ok(stockAutomatic.startsWith("Use `message` with `final=false` for progress. "));
  assert.ok(stockToolOwned.includes(" For progress, set `final=false`. "));
  assert.deepEqual(JSON.parse(execFileSync(process.execPath, [patchPath], {env, encoding: "utf8"})), {core: "patched", slack: "patched", delivery: "patched"});
  const patchedCore = Object.values(read(core)).find((source) => source.includes("function buildGroupChatContext"));
  const prompt = groupChatContext(patchedCore);
  assert.match(prompt, /governed by the operator's channel rules/);
  assert.match(prompt, /An explicit mention always gets a response/);
  assert.match(prompt, /Follow the operator's reply-style rules/);
  assert.doesNotMatch(prompt, /mostly lurk|document-style spacing/);
  const hints = Object.values(read(slack)).find((source) => source.includes("inboundFormattingHints"));
  assert.match(hints, /the gateway renders it for Slack/);
  assert.doesNotMatch(hints, /presentation table blocks|converts them to Slack mrkdwn/);
  // Only the progress invitation changes; every other sentence of both variants is stock.
  assert.deepEqual(deliveryGuidance(core), [
    stockAutomatic.replace("Use `message` with `final=false` for progress.", `Send with \`message\` and \`final=false\` ${humanOnly}`),
    stockToolOwned.replace("For progress, set `final=false`.", `Set \`final=false\` ${humanOnly}`),
  ]);
  for (const dir of [core, slack]) for (const name of fs.readdirSync(dir)) execFileSync(process.execPath, ["--check", path.join(dir, name)]);
  const snapshot = [read(core), read(slack)];
  assert.deepEqual(JSON.parse(execFileSync(process.execPath, [patchPath], {env, encoding: "utf8"})), {core: "already patched", slack: "already patched", delivery: "already patched"});
  assert.deepEqual([read(core), read(slack)], snapshot);
});

test("fails closed when either progress-send sentence is not the stock text", (t) => {
  for (const sentence of ["Use \\`message\\` with \\`final=false\\` for progress.", "For progress, set \\`final=false\\`."]) {
    const {env, core} = stockCopy(t, bundles);
    const [name, source] = deliveryBundle(core);
    const changed = source.replace(sentence, "Post progress as you go.");
    assert.notEqual(changed, source);
    fs.writeFileSync(path.join(core, name), changed);
    assert.throws(() => execFileSync(process.execPath, [patchPath], {env, stdio: "pipe"}), /Reply-delivery progress lines changed/);
    assert.equal(fs.readFileSync(path.join(core, name), "utf8"), changed);
  }
});

test("rejects other core versions", (t) => {
  const {env} = stockCopy(t, bundles);
  fs.writeFileSync(path.join(env.OPENCLAW_PACKAGE_ROOT, "package.json"), JSON.stringify({version: "2026.12.10"}));
  assert.throws(() => execFileSync(process.execPath, [patchPath], {env, stdio: "pipe"}), /Unsupported OpenClaw core version/);
});
