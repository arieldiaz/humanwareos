import assert from "node:assert/strict";
import test from "node:test";
import { readFileSync } from "node:fs";

import {
  addReactionsInOrder,
  slackApi,
  buildRunReactionNames,
  createKeyedSerialQueue,
  resolveHarnessTile,
  resolveModelTile,
  resolveBotUserId,
  resolveConfiguredThinking,
  slackRouteFromSessionKey,
  resolveSlackChannelId,
  resolveDataRoot,
  normalizeThinkingLevel,
  resolveThinkingTile,
  retrySlackRateLimit,
  resolveSlackRuntimeModule,
  loadSessionProvenance,
  resolveSelectedHarness,
} from "./index.js";
import runSignaturePlugin from "./index.js";

test("registers transport hooks without semantic collaboration hooks", () => {
  const hooks = [];
  runSignaturePlugin.register({
    config: {},
    on(name) {
      hooks.push(name);
    },
  });
  assert.equal(hooks.includes("before_dispatch"), true);
  assert.equal(hooks.includes("inbound_claim"), false);
  assert.equal(hooks.includes("before_prompt_build"), true, "only the thread-mode line uses it");
  assert.equal(hooks.includes("before_tool_call"), true);
  assert.equal(hooks.includes("reply_payload_sending"), false);
  assert.ok(hooks.includes("llm_input"));
  assert.ok(hooks.includes("model_call_started"));
  assert.ok(hooks.includes("agent_end"));
  assert.ok(hooks.includes("message_sent"));
});

test("registers the Slack workflow tools with the thread's root session", () => {
  const tools = [];
  runSignaturePlugin.register({
    config: {},
    on() {},
    registerTool(factory, options) {
      tools.push({ factory, options });
    },
  });
  assert.deepEqual(tools.map(tool => tool.options.name), ["start_work_thread", "close_thread", "set_thread_status", "switch_model"]);
  const manifest = JSON.parse(readFileSync(new URL("./openclaw.plugin.json", import.meta.url), "utf8"));
  assert.deepEqual(manifest.contracts.tools, tools.map(tool => tool.options.name));
  assert.equal(tools[0].factory.contextVersion, 2);
  assert.equal(tools[0].factory.create({ messageChannel: "discord", agentId: "max" }), undefined);
  const tool = tools[0].factory.create({
    messageChannel: "slack",
    nativeChannelId: "C123",
    agentId: "max",
    agentAccountId: "max",
  });
  assert.equal(tool.name, "start_work_thread");
  assert.deepEqual(tool.parameters.required, ["title", "summary", "detail"]);
  assert.ok(tool.parameters.properties.channel);
  assert.match(tool.description, /thread's own root session/);
});

test("exposes start_work_thread to claude-cli loopback sessions that lack nativeChannelId", () => {
  const tools = [];
  runSignaturePlugin.register({ config: {}, on() {}, registerTool(factory, options) { tools.push({ factory, options }); } });
  const sessionKey = "agent:liv:slack:channel:c0br94zuu9y:thread:1791466852.431599";
  // Shape built by OpenClaw 2026.11.2 tool-resolution for the loopback surface: agentId from the session key, no nativeChannelId or sender.
  const fromSessionKey = tools[0].factory.create({ messageChannel: "slack", agentId: "liv", sessionKey });
  assert.equal(fromSessionKey?.name, "start_work_thread");
  const fromDelivery = tools[0].factory.create({ messageChannel: "slack", agentId: "liv", agentAccountId: "liv", sessionKey: "agent:liv:main", deliveryContext: { channel: "slack", to: "channel:C0BR94ZUU9Y" } });
  assert.equal(fromDelivery?.name, "start_work_thread");
  assert.equal(tools[0].factory.create({ messageChannel: "slack", agentId: "liv", sessionKey: "agent:liv:main" }), undefined);
});

// --- tiles ---

test("maps the configured model and harness tiles", () => {
  assert.equal(resolveModelTile("claude-cli/claude-opus-5"), ":m_opus:");
  assert.equal(resolveModelTile("claude-fable-5"), ":m_fable:");
  assert.equal(resolveModelTile("openai/gpt-5.6-sol"), ":m_gpt_sol:");
  assert.equal(resolveModelTile("ollama/qwen3:32b"), ":m_qwen_dense:");
  assert.equal(resolveModelTile("qwen3:30b-a3b"), ":m_qwen_moe:");
  assert.equal(resolveModelTile("ollama/llama3.3:70b"), ":m_llama:");
  assert.equal(resolveModelTile("cursor/auto"), ":m_cursor_auto:");
  assert.equal(resolveModelTile("cursor/cursor-grok-4.6-high"), ":m_grok:");
  assert.equal(resolveModelTile("cursor-agent/grok-4.7-low-fast"), ":m_grok:");
  assert.equal(resolveModelTile("mystery"), undefined);
  assert.equal(resolveHarnessTile("codex"), ":h_codex:");
  assert.equal(resolveHarnessTile("claude-cli"), ":h_cc:");
  assert.equal(resolveHarnessTile("cursor-agent"), ":h_cursor:");
  assert.equal(resolveHarnessTile("cursor"), ":h_cursor:");
  assert.equal(resolveHarnessTile("opencode"), ":h_opencode:");
  // Exact ids only: provider names, model refs and session keys are not harnesses.
  assert.equal(resolveHarnessTile("anthropic"), undefined);
  assert.equal(resolveHarnessTile("agent:max:opencode:x"), undefined);
  assert.equal(resolveHarnessTile("toString"), undefined);
  assert.equal(resolveHarnessTile(undefined), undefined);
});

test("normalizes provider thinking vocabularies without guessing", () => {
  assert.equal(normalizeThinkingLevel("off"), "off");
  assert.equal(normalizeThinkingLevel("none"), "off");
  assert.equal(normalizeThinkingLevel("minimal"), "low");
  assert.equal(normalizeThinkingLevel("medium"), "medium");
  assert.equal(normalizeThinkingLevel("high"), "high");
  assert.equal(normalizeThinkingLevel("xhigh"), "max");
  assert.equal(normalizeThinkingLevel("adaptive"), "auto");
  assert.equal(normalizeThinkingLevel("banana"), undefined);
  assert.equal(normalizeThinkingLevel(undefined), undefined);
});

test("uses the resolved think level for the tile and omits when unknown", () => {
  assert.equal(resolveThinkingTile({ thinkLevel: "high" }), ":think_high:");
  assert.equal(resolveThinkingTile({ reasoningEffort: "xhigh" }), ":think_max:");
  assert.equal(resolveThinkingTile({}), undefined);
});

test("builds the compact model harness signature", () => {
  const provenance = { model: "claude-opus-5", provider: "anthropic", harnessId: "claude-cli", thinkLevel: "off" };
  assert.deepEqual(buildRunReactionNames(provenance), ["m_opus", "h_cc", "think_off"]);
  // A provider name is not a harness id.
  assert.deepEqual(buildRunReactionNames({ model: "claude-opus-5", provider: "claude-cli", thinkLevel: "off" }), ["m_opus", "think_off"]);
});

test("native-local reaction signatures omit harness and unknown thinking", () => {
  assert.deepEqual(
    buildRunReactionNames({ model: "ollama/llama3.3:70b", provider: "ollama" }),
    ["m_llama"],
  );
});

test("lays per-message reactions sequentially in canonical order", async () => {
  const observed = [];
  await addReactionsInOrder(["m_gpt_sol", "h_codex", "think_high"], async (name) => {
    await Promise.resolve();
    observed.push(name);
  });
  assert.deepEqual(observed, ["m_gpt_sol", "h_codex", "think_high"]);
});

test("constructs the serializer used by the per-message reaction hook", () => {
  const source = readFileSync(new URL("./plugin-runtime.mjs", import.meta.url), "utf8");
  assert.match(source, /const serializeRunStrip = createKeyedSerialQueue\(\);/);
  assert.match(source, /await serializeRunStrip\(`/);
});

// --- infrastructure ---

test("serializes concurrent run-strip writes for the same root", async () => {
  const queue = createKeyedSerialQueue();
  const order = [];
  const first = queue("root", async () => {
    await new Promise((resolve) => setTimeout(resolve, 20));
    order.push("first");
  });
  const second = queue("root", async () => {
    order.push("second");
  });
  await Promise.all([first, second]);
  assert.deepEqual(order, ["first", "second"]);
});

test("retries Slack rate limits using retry-after", async () => {
  let calls = 0;
  const slept = [];
  const result = await retrySlackRateLimit(async () => {
    calls += 1;
    if (calls < 3) {
      const error = new Error("rate limit");
      error.data = { error: "ratelimited", retry_after: 1 };
      throw error;
    }
    return "done";
  }, { sleep: async (ms) => slept.push(ms) });
  assert.equal(result, "done");
  assert.equal(calls, 3);
  assert.deepEqual(slept, [1000, 1000]);
});

test("recovers the canonical Slack route from the session key", () => {
  assert.deepEqual(
    slackRouteFromSessionKey("agent:liv:slack:channel:c0bkfafgj72:thread:1787577204.722849"),
    { channel: "C0BKFAFGJ72", rootTs: "1787577204.722849" },
  );
  assert.equal(slackRouteFromSessionKey("agent:liv:main"), undefined);
});

test("asks Slack for the bot user id once per token", async () => {
  let calls = 0;
  const call = async () => { calls += 1; return { user_id: "UBOT" }; };
  const cache = new Map();
  assert.equal(await resolveBotUserId("tok", cache, call), "UBOT");
  assert.equal(await resolveBotUserId("tok", cache, call), "UBOT");
  assert.equal(calls, 1);
});

test("returns no bot id rather than throwing when auth.test fails", async () => {
  const call = async () => { throw new Error("down"); };
  assert.equal(await resolveBotUserId("tok", new Map(), call), undefined);
});

test("form-encodes the Slack call, because JSON bodies fail the read methods", async () => {
  const original = globalThis.fetch;
  let captured;
  globalThis.fetch = async (url, options) => {
    captured = { url, options };
    return { json: async () => ({ ok: true, messages: [] }) };
  };
  try {
    await slackApi("conversations.replies", "tok", { channel: "C0B", ts: "1.2", limit: 1 });
  } finally {
    globalThis.fetch = original;
  }
  assert.match(captured.options.headers["content-type"], /x-www-form-urlencoded/);
  assert.equal(captured.options.body, "channel=C0B&ts=1.2&limit=1");
});

test("resolves the newest Slack package and its hashed runtime chunk", () => {
  const tree = {
    "/proj": ["openclaw-slack-aaa", "openclaw-slack-bbb", "other"],
    "/proj/openclaw-slack-bbb/node_modules/@openclaw/slack/dist": ["actions.runtime-123.js", "accounts.runtime-456.js"],
  };
  const path = resolveSlackRuntimeModule("actions", {
    projectsDir: "/proj",
    list: (dir) => tree[dir] ?? [],
    stat: (path) => ({ mtimeMs: path.endsWith("bbb") ? 2 : 1 }),
  });
  assert.equal(path, "/proj/openclaw-slack-bbb/node_modules/@openclaw/slack/dist/actions.runtime-123.js");
  assert.throws(() => resolveSlackRuntimeModule("actions", { projectsDir: "/proj", list: () => [], stat: () => ({ mtimeMs: 0 }) }));
});

test("resolves Slack 2026.11.2 named exports through the stable runtime API", () => {
  const dist = "/proj/openclaw-slack-current/node_modules/@openclaw/slack/dist";
  const options = {
    projectsDir: "/proj",
    list: (dir) => dir === "/proj" ? ["openclaw-slack-current"] : [
      "actions-fh66A6lc.js", "action-runtime.runtime-CEhbmS-Z.js", "accounts.runtime-DRuEK6mL.js", "runtime-api.js",
    ],
    stat: () => ({ mtimeMs: 1 }),
  };
  for (const kind of ["actions", "accounts"]) {
    assert.equal(resolveSlackRuntimeModule(kind, options), `${dist}/runtime-api.js`);
  }
  assert.throws(() => resolveSlackRuntimeModule("unknown", options), /no unknown runtime chunk/);
});

test("does not substitute an internal Slack chunk with minified exports", () => {
  assert.throws(() => resolveSlackRuntimeModule("actions", {
    projectsDir: "/proj",
    list: (dir) => dir === "/proj" ? ["openclaw-slack-current"] : ["actions-fh66A6lc.js", "action-runtime.runtime-CEhbmS-Z.js"],
    stat: () => ({ mtimeMs: 1 }),
  }), /no actions runtime chunk/);
});

const PROFILE_CONFIG = {
  agents: {
    defaults: {
      models: {
        "anthropic/*": { agentRuntime: { id: "claude-cli" } },
      },
    },
    entries: {
      liv: { model: { primary: "anthropic/claude-opus-5-5" }, runtime: { type: "embedded" } },
    },
  },
};

test("the selected profile harness is carried by run provenance into the reply signature", async () => {
  const sessionKey = "agent:liv:slack:channel:c0bkfafgj72:thread:1.2";
  const provenance = await loadSessionProvenance(PROFILE_CONFIG, sessionKey, async () => ({model: "claude-opus-5-5", modelProvider: "anthropic"}));
  assert.deepEqual(buildRunReactionNames(provenance), ["m_opus", "h_cc"]);
  assert.equal(resolveSelectedHarness(PROFILE_CONFIG, "liv", {agentHarnessId: "codex"}), "codex");
  assert.equal(resolveSelectedHarness({agents: {entries: {liv: {}}}}, "liv", {modelProvider: "claude-cli"}), undefined);
  assert.equal(resolveSelectedHarness(PROFILE_CONFIG, "liv", {modelProvider: "anthropic", model: "claude-opus-5"}), "claude-cli", "a model no profile names follows its provider");
});

test("the signature follows a mid-thread model switch, read fresh from the session row per message", async () => {
  const sessionKey = "agent:liv:slack:channel:c0bkfafgj72:thread:1794312366.527659";
  // The thread started on the configured default and was switched with switch_model: the row carries both.
  const row = {model: "claude-fable-5-1", modelProvider: "anthropic", modelOverride: "claude-fable-5-1", providerOverride: "anthropic", thinkingLevel: "medium"};
  const provenance = await loadSessionProvenance(PROFILE_CONFIG, sessionKey, async () => row);
  assert.deepEqual(buildRunReactionNames(provenance), ["m_fable", "h_cc", "think_medium"], "the provider rule names the harness of a model no profile lists");
  assert.equal(await loadSessionProvenance(PROFILE_CONFIG, sessionKey, async () => undefined), undefined);
  assert.equal(await loadSessionProvenance(PROFILE_CONFIG, sessionKey, async () => ({})), undefined);
});

test("configured thinking default resolves per agent with a global fallback", () => {
  const config = { agents: { defaults: { thinkingDefault: "low" }, list: [{ id: "max", thinkingDefault: "high" }] } };
  assert.equal(resolveConfiguredThinking(config, "max"), "high");
  assert.equal(resolveConfiguredThinking(config, "MAX"), "high");
  assert.equal(resolveConfiguredThinking(config, "liv"), "low");
  assert.equal(resolveConfiguredThinking(undefined, "max"), undefined);
  assert.equal(resolveConfiguredThinking(config, undefined), undefined);
});

test("resolves the canonical data root explicitly or from an agent workspace", () => {
  const config = { agents: { entries: { liv: { workspace: "/srv/humanware/working/agents/liv" } } } };
  assert.equal(resolveDataRoot(config, {}, "liv", {}), "/srv/humanware");
  assert.equal(resolveDataRoot(config, { dataRoot: "/data" }, "liv", {}), "/data");
  assert.equal(resolveDataRoot({ agents: { entries: { liv: { workspace: "/tmp/liv" } } } }, {}, "liv", {}), undefined);
});

test("resolves Slack DM destinations from the canonical session route", () => {
  const ctx = { sessionKey: "agent:liv:slack:channel:D012ABC:thread:123.456" };
  assert.equal(resolveSlackChannelId({ to: "USER:U012ABC" }, ctx), "D012ABC");
  assert.equal(resolveSlackChannelId({ to: "channel:C012ABC" }, ctx), "C012ABC");
});

test("maps Astra to its Slack model tile", () => {
  assert.equal(resolveModelTile("openai/gpt-6-astra"), ":stars:");
  assert.equal(resolveModelTile("xai/grok-4.7"), ":m_grok:");
});

test("canonical keyed agents retain their thinking default after migration", () => {
  const config = {agents: {defaults: {thinkingDefault: "low"}, entries: {liv: {thinkingDefault: "high"}}}};
  assert.equal(resolveConfiguredThinking(config, "LIV"), "high");
  assert.equal(resolveConfiguredThinking(config, "max"), "low");
});

test('agent reaction calls cannot add, remove, or clear lifecycle tiles', () => {
  const hooks = new Map();
  runSignaturePlugin.register({config: {}, on: (name, fn) => hooks.set(name, fn)});
  const guard = hooks.get('before_tool_call');
  for (const emoji of ['calendar', ':hand:', '✅', 'construction', ':construction:', '🚧', ''])
    assert.equal(guard({toolName: 'message', params: {action: 'react', emoji}}, {}).block, true);
  assert.equal(guard({toolName: 'message', params: {action: 'react', emoji: 'thumbsup'}}, {}), undefined);
});

test('a run end and every recorded lifecycle change rewrite the sessions change marker', async (t) => {
  const {mkdtemp, rm, readFile} = await import('node:fs/promises');
  const {tmpdir} = await import('node:os');
  const {join} = await import('node:path');
  const dataRoot = await mkdtemp(join(tmpdir(), 'marker-'));
  t.after(() => rm(dataRoot, {recursive: true, force: true}));
  const hooks = {};
  runSignaturePlugin.register({config: {}, pluginConfig: {dataRoot}, on: (name, fn) => (hooks[name] ??= []).push(fn), registerTool() {}});
  const marker = join(dataRoot, 'generated/sessions/.changed');
  for (const hook of hooks.agent_end) await hook({sessionKey: 'agent:liv:cron:nightly', runId: 'r1'}, {});
  assert.match(await readFile(marker, 'utf8'), /^\d{4}-\d\d-\d\dT/, 'a run end outside Slack still marks a change');
  await rm(marker);
  for (const hook of hooks.llm_input) await hook({sessionKey: 'agent:liv:slack:channel:c1:thread:1790050400.000001', runId: 'r2'}, {});
  assert.ok(await readFile(marker, 'utf8'), 'the working lifecycle record marks a change');
});
