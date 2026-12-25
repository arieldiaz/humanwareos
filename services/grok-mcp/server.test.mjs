import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { execFileSync, spawn } from "node:child_process";
import { cp, mkdtemp, mkdir, readFile, rm, writeFile, symlink } from "node:fs/promises";
import { connect, createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";

import { Client, StreamableHTTPClientTransport } from "@modelcontextprotocol/client";

import { SlackPoster, Store, VoiceIntake } from "../voice-intake/intake.mjs";
import { validateConfig } from "./bridge.mjs";
import { createBridgeHttpServer } from "./server.mjs";

const TOKEN = "test-token-with-at-least-thirty-two-characters";
const OWNER_PASSWORD = "test-owner-password-with-enough-entropy";
const MUSE_KEY = "test-muse-door-key-with-at-least-thirty-two-characters";

function doorRoots(id) {
  return {
    workRoot: `working/integrations/${id}`,
    memoryProposalRoot: `evidence/memory/proposals/${id}`,
    artifactStageRoot: `working/integrations/${id}/artifacts`,
  };
}

function testConfig() {
  const contextFiles = [
    { id: "projects", label: "Projects", path: "current/projects/current.md", maxBytes: 1000 },
    { id: "memory", label: "Memory", path: "current/memory/index.md", maxBytes: 1000 },
  ];
  return {
    schemaVersion: 2,
    id: "grok-mcp",
    listen: "127.0.0.1:0",
    publicOrigin: "https://grok-mcp.example.com",
    oauth: { authorizePath: "/oauth/authorize", tokenPath: "/oauth/token", scopes: ["humanware"] },
    clients: [
      { id: "grok", label: "Grok", mountPath: "/grok", oauth: { clientId: "grok-humanware", allowedRedirectHosts: ["grok.com", "x.ai"] }, contextFiles, ...doorRoots("grok") },
      { id: "muse", label: "Muse", mountPath: "/muse", keyEnv: "MUSE_MCP_KEY", contextFiles: [contextFiles[1]], ...doorRoots("muse") },
    ],
  };
}

async function fixture({ keys = { muse: MUSE_KEY }, healthLog, capture } = {}) {
  const root = await mkdtemp(join(tmpdir(), "humanware-grok-mcp-"));
  await mkdir(join(root, "current/projects"), { recursive: true });
  await mkdir(join(root, "current/memory"), { recursive: true });
  await writeFile(join(root, "current/projects/current.md"), "# Projects\n\nShip the bridge.\n");
  await writeFile(join(root, "current/memory/index.md"), "# Memory\n\nCurrent facts.\n");
  const config = testConfig();
  if (capture) config.clients[1].capture = true;
  if (healthLog) config.clients[0].healthLog = healthLog;
  const server = createBridgeHttpServer({ config, dataRoot: root, token: TOKEN, ownerPassword: OWNER_PASSWORD, keys });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const address = server.address();
  const url = new URL(`http://127.0.0.1:${address.port}/grok`);
  const museUrl = new URL(`http://127.0.0.1:${address.port}/muse`);
  return { root, server, url, museUrl, config };
}

async function freePort() {
  const probe = createServer();
  await new Promise((resolve) => probe.listen(0, "127.0.0.1", resolve));
  const { port } = probe.address();
  await new Promise((resolve) => probe.close(resolve));
  return port;
}

async function grokTokens(origin) {
  const verifier = "oauth-test-verifier-with-at-least-forty-three-characters-123456";
  const redirectUri = "https://grok.com/connectors-oauth-exchange-code/";
  const params = new URLSearchParams({ response_type: "code", client_id: "grok-humanware", redirect_uri: redirectUri, state: "s", code_challenge: createHash("sha256").update(verifier).digest("base64url"), code_challenge_method: "S256", password: OWNER_PASSWORD });
  const approved = await fetch(`${origin}/oauth/authorize`, { method: "POST", redirect: "manual", headers: { "Content-Type": "application/x-www-form-urlencoded" }, body: params });
  const code = new URL(approved.headers.get("location")).searchParams.get("code");
  const exchanged = await fetch(`${origin}/oauth/token`, { method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded" }, body: new URLSearchParams({ grant_type: "authorization_code", redirect_uri: redirectUri, code, code_verifier: verifier }) });
  return exchanged.json();
}

const INITIALIZE = JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-11-25", capabilities: {}, clientInfo: { name: "test", version: "1" } } });

function knock(url, bearer) {
  return fetch(url, { method: "POST", headers: { Authorization: `Bearer ${bearer}`, "Content-Type": "application/json", Accept: "application/json, text/event-stream" }, body: INITIALIZE });
}

async function connected(url, token = TOKEN) {
  const client = new Client({ name: "humanware-test", version: "1.0.0" });
  const transport = new StreamableHTTPClientTransport(url, {
    requestInit: { headers: { Authorization: `Bearer ${token}` } },
  });
  await client.connect(transport);
  return client;
}

test("supports OAuth authorization code with PKCE for Grok", async (t) => {
  const { server, url } = await fixture();
  t.after(() => server.close());
  const origin = new URL(url).origin;
  const verifier = "oauth-test-verifier-with-at-least-forty-three-characters-123456";
  const challenge = createHash("sha256").update(verifier).digest("base64url");
  const redirectUri = "https://grok.com/connectors-oauth-exchange-code/";
  const params = new URLSearchParams({ response_type: "code", client_id: "grok-humanware", redirect_uri: redirectUri, state: "test-state", code_challenge: challenge, code_challenge_method: "S256", scope: "humanware" });

  const authorize = await fetch(`${origin}/oauth/authorize?${params}`);
  assert.equal(authorize.status, 200);
  assert.doesNotMatch(authorize.headers.get("content-security-policy"), /form-action/);
  assert.match(await authorize.text(), /Authorize Grok/);

  params.set("password", OWNER_PASSWORD);
  const approved = await fetch(`${origin}/oauth/authorize`, { method: "POST", redirect: "manual", headers: { "Content-Type": "application/x-www-form-urlencoded" }, body: params });
  assert.equal(approved.status, 302);
  const callback = new URL(approved.headers.get("location"));
  assert.equal(callback.searchParams.get("state"), "test-state");

  const exchanged = await fetch(`${origin}/oauth/token`, { method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded" }, body: new URLSearchParams({ grant_type: "authorization_code", redirect_uri: redirectUri, code: callback.searchParams.get("code"), code_verifier: verifier }) });
  assert.equal(exchanged.status, 200);
  const tokens = await exchanged.json();
  assert.equal(tokens.token_type, "Bearer");
  assert.ok(tokens.refresh_token);

  const wrongClient = await fetch(`${origin}/oauth/token`, { method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded" }, body: new URLSearchParams({ grant_type: "refresh_token", client_id: "other-client", refresh_token: tokens.refresh_token }) });
  assert.equal(wrongClient.status, 400);
  assert.deepEqual(await wrongClient.json(), { error: "invalid_client" });

  const client = await connected(url, tokens.access_token);
  t.after(() => client.close());
  assert.equal((await client.listTools()).tools.length, 5);
});

test("publishes OAuth metadata and rejects untrusted redirects", async (t) => {
  const { server, url } = await fixture();
  t.after(() => server.close());
  const origin = new URL(url).origin;
  const metadata = await fetch(`${origin}/.well-known/oauth-authorization-server`).then((response) => response.json());
  assert.equal(metadata.token_endpoint, "https://grok-mcp.example.com/oauth/token");
  const openidMetadata = await fetch(`${origin}/.well-known/openid-configuration`).then((response) => response.json());
  assert.equal(openidMetadata.authorization_endpoint, "https://grok-mcp.example.com/oauth/authorize");
  for (const path of ["/.well-known/oauth-protected-resource", "/.well-known/oauth-protected-resource/grok"]) {
    const protectedMetadata = await fetch(`${origin}${path}`).then((response) => response.json());
    assert.equal(protectedMetadata.resource, "https://grok-mcp.example.com/grok");
  }
  const rejected = await fetch(`${origin}/oauth/authorize?${new URLSearchParams({ response_type: "code", client_id: "grok-humanware", redirect_uri: "https://evil.example/callback", state: "state", code_challenge: "a".repeat(43), code_challenge_method: "S256" })}`);
  assert.equal(rejected.status, 400);
});

test("requires bearer auth and exposes five bounded tools", async (t) => {
  const { server, url } = await fixture();
  t.after(() => server.close());
  const response = await fetch(url, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-11-25", capabilities: {}, clientInfo: { name: "test", version: "1" } } }),
  });
  assert.equal(response.status, 401);
  const client = await connected(url);
  t.after(() => client.close());
  const listed = await client.listTools();
  assert.deepEqual(listed.tools.map((item) => item.name).sort(), ["get_context", "propose_memory", "record_turn", "save_work", "stage_artifact"]);
});

test("serves MCP only at the configured mount path", async (t) => {
  const { server, url } = await fixture();
  t.after(() => server.close());
  const response = await fetch(new URL("/mcp", url), {
    method: "POST",
    headers: { Authorization: `Bearer ${TOKEN}`, "Content-Type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-11-25", capabilities: {}, clientInfo: { name: "test", version: "1" } } }),
  });
  assert.equal(response.status, 404);
});

test("reads only configured context and makes write tools idempotent", async (t) => {
  const { root, server, url } = await fixture();
  t.after(() => server.close());
  const client = await connected(url);
  t.after(() => client.close());

  const context = await client.callTool({ name: "get_context", arguments: { sections: ["projects"] } });
  assert.equal(context.structuredContent.context.length, 1);
  assert.match(context.structuredContent.context[0].content, /Ship the bridge/);

  const turn = {
    operationId: "turn-1",
    conversationId: "conversation-1",
    userText: "Please build it.",
    assistantText: "Built and verified.",
    occurredAt: "2026-10-19T14:00:00Z",
  };
  const first = await client.callTool({ name: "record_turn", arguments: turn });
  const second = await client.callTool({ name: "record_turn", arguments: turn });
  assert.equal(first.structuredContent.replay, false);
  assert.equal(second.structuredContent.replay, true);
  const stored = JSON.parse(await readFile(join(root, first.structuredContent.location.slice(5)), "utf8"));
  assert.equal(stored.userText, turn.userText);

  const conflict = await client.callTool({ name: "record_turn", arguments: { ...turn, assistantText: "Different" } });
  assert.equal(conflict.isError, true);
  assert.match(conflict.content[0].text, /different input/);
});

test("one conversation is one session folder holding the whole exchange", async (t) => {
  const { root, server, url } = await fixture();
  t.after(() => server.close());
  const client = await connected(url);
  t.after(() => client.close());
  const conversationId = "conversation-1";
  const folderName = `grok-${createHash("sha256").update(conversationId).digest("hex").slice(0, 16)}`;
  const turn = (n) => ({ operationId: `turn-${n}`, conversationId, userText: `Question ${n}`, assistantText: `Answer ${n}`, occurredAt: `2026-10-19T14:0${n}:00Z` });
  const work = { operationId: "work-1", conversationId, title: "The plan", content: "Steps.", createdAt: "2026-10-19T14:05:00Z" };

  const first = await client.callTool({ name: "record_turn", arguments: turn(1) });
  await client.callTool({ name: "record_turn", arguments: turn(2) });
  const saved = await client.callTool({ name: "save_work", arguments: work });
  const folder = first.structuredContent.session;
  assert.match(folder, new RegExp(`^data:evidence/sessions/\\d{4}/\\d{2}/${folderName}$`));
  assert.equal(saved.structuredContent.session, folder);
  assert.ok(first.structuredContent.location.startsWith(`${folder}/turns/`));

  const read = (name) => readFile(join(root, folder.slice(5), name), "utf8");
  const session = JSON.parse(await read("session.json"));
  assert.deepEqual({ ...session, startedAt: undefined, updatedAt: undefined }, { schema: "humanware.connect-session.v1", id: `grok:${folderName.slice(5)}`, origin: "connect", source: "grok", conversationId, startedAt: undefined, updatedAt: undefined });
  assert.ok(Date.parse(session.updatedAt) >= Date.parse(session.startedAt));
  const lines = (await read("transcript.jsonl")).trim().split("\n").map((line) => JSON.parse(line));
  assert.deepEqual(lines.map((line) => [line.role, line.text ?? line.toolResults[0].text, line.source, line.seq, line.ts]), [
    ["user", "Question 1", "grok", 0, "2026-10-19T14:01:00Z"],
    ["assistant", "Answer 1", "grok", 1, "2026-10-19T14:01:00Z"],
    ["user", "Question 2", "grok", 2, "2026-10-19T14:02:00Z"],
    ["assistant", "Answer 2", "grok", 3, "2026-10-19T14:02:00Z"],
    ["toolResult", `The plan: ${saved.structuredContent.location}`, "grok", 4, "2026-10-19T14:05:00Z"],
  ]);
  assert.ok(lines.every((line) => line.sessionId === session.id));
  assert.equal(lines[4].toolResults[0].name, "save_work");

  // A replay answers from the operation's own file and adds no line.
  const replayed = await client.callTool({ name: "record_turn", arguments: turn(1) });
  const savedAgain = await client.callTool({ name: "save_work", arguments: work });
  assert.deepEqual([replayed.structuredContent.replay, savedAgain.structuredContent.replay], [true, true]);
  assert.equal((await read("transcript.jsonl")).trim().split("\n").length, 5);
  assert.deepEqual(JSON.parse(await read("session.json")), session);

  // Another conversation is another folder.
  const other = await client.callTool({ name: "record_turn", arguments: { ...turn(1), operationId: "turn-9", conversationId: "conversation-2" } });
  assert.notEqual(other.structuredContent.session, folder);
});

test("proposals do not mutate current memory and staged artifacts escape supplied HTML", async (t) => {
  const { root, server, url } = await fixture();
  t.after(() => server.close());
  const client = await connected(url);
  t.after(() => client.close());
  const before = await readFile(join(root, "current/memory/index.md"), "utf8");

  const proposal = await client.callTool({
    name: "propose_memory",
    arguments: { operationId: "memory-1", conversationId: "conversation-1", subject: "Bridge ready", facts: ["The bridge passed tests."], sources: ["https://example.com/pr/1"] },
  });
  assert.equal(proposal.structuredContent.currentMemoryChanged, false);
  assert.equal(await readFile(join(root, "current/memory/index.md"), "utf8"), before);

  const staged = await client.callTool({
    name: "stage_artifact",
    arguments: { operationId: "artifact-1", conversationId: "conversation-1", project: "humanware-os", title: "Bridge <review>", content: "<script>alert(1)</script>" },
  });
  assert.equal(staged.structuredContent.promoted, false);
  const html = await readFile(join(root, staged.structuredContent.location.slice(5), "index.html"), "utf8");
  assert.doesNotMatch(html, /<script>alert/);
  assert.match(html, /&lt;script&gt;alert\(1\)&lt;\/script&gt;/);
});


test("a door opens only to its own credentials", async (t) => {
  const { server, url, museUrl } = await fixture();
  t.after(() => server.close());
  const tokens = await grokTokens(url.origin);

  assert.equal((await knock(museUrl, MUSE_KEY)).status, 200);
  assert.equal((await knock(url, MUSE_KEY)).status, 401);
  assert.equal((await knock(url, tokens.access_token)).status, 200);
  assert.equal((await knock(museUrl, tokens.access_token)).status, 401);
  assert.equal((await knock(url, tokens.refresh_token)).status, 401);

  const unauthenticated = await fetch(museUrl, { method: "POST", headers: { "Content-Type": "application/json" }, body: INITIALIZE });
  assert.equal(unauthenticated.status, 401);
  assert.doesNotMatch(unauthenticated.headers.get("www-authenticate"), /resource_metadata/);
  assert.equal((await fetch(`${url.origin}/.well-known/oauth-protected-resource/muse`)).status, 404);
});

test("each door reads its own list and writes under its own name", async (t) => {
  const { root, server, url, museUrl } = await fixture();
  t.after(() => server.close());
  const client = await connected(museUrl, MUSE_KEY);
  t.after(() => client.close());

  const context = await client.callTool({ name: "get_context", arguments: {} });
  assert.deepEqual(context.structuredContent.context.map((section) => section.id), ["memory"]);
  const refused = await client.callTool({ name: "get_context", arguments: { sections: ["projects"] } });
  assert.equal(refused.isError, true);

  const turn = await client.callTool({ name: "record_turn", arguments: { operationId: "turn-1", conversationId: "c-1", userText: "Hello.", assistantText: "Recorded." } });
  assert.match(turn.structuredContent.location, /^data:evidence\/sessions\/\d{4}\/\d{2}\/muse-[0-9a-f]{16}\/turns\//);
  assert.equal(JSON.parse(await readFile(join(root, turn.structuredContent.location.slice(5)), "utf8")).source, "muse");

  // What a key-holding app says the owner said is labeled as the app's report; an app that signs in is unchanged.
  const roles = async (answer) => (await readFile(join(root, answer.structuredContent.session.slice(5), "transcript.jsonl"), "utf8")).trim().split("\n").map((line) => JSON.parse(line).role);
  const record = async (answer) => JSON.parse(await readFile(join(root, answer.structuredContent.location.slice(5)), "utf8"));
  assert.deepEqual(await roles(turn), ["reportedUser", "assistant"]);
  assert.equal((await record(turn)).reportedBy, "muse");
  const grok = await connected(url);
  t.after(() => grok.close());
  const spoken = await grok.callTool({ name: "record_turn", arguments: { operationId: "turn-1", conversationId: "c-1", userText: "Hello.", assistantText: "Recorded." } });
  assert.deepEqual(await roles(spoken), ["user", "assistant"]);
  assert.equal((await record(spoken)).reportedBy, undefined);

  const proposal = await client.callTool({ name: "propose_memory", arguments: { operationId: "memory-1", conversationId: "c-1", subject: "A fact", facts: ["It is so."] } });
  assert.match(proposal.structuredContent.location, /^data:evidence\/memory\/proposals\/muse\/muse-proposal-/);
  assert.equal(JSON.parse(await readFile(join(root, proposal.structuredContent.location.slice(5)), "utf8")).source.provider, "muse");
});

test("a door without its key stays shut while the others serve", async (t) => {
  const { server, url, museUrl } = await fixture({ keys: { muse: "too-short" } });
  t.after(() => server.close());
  assert.equal((await knock(museUrl, "too-short")).status, 401);
  assert.equal((await knock(url, TOKEN)).status, 200);
  const health = await fetch(`${url.origin}/health`).then((response) => response.json());
  assert.deepEqual(health, { status: "ok", doors: { grok: { oauth: true, key: false }, muse: { oauth: false, key: false } } });
});

process.env.HUMANWARE_TIME_ZONE = "America/New_York";
const HEALTH_PY = new URL("../../ops/health/health.py", import.meta.url).pathname;
const MEAL = { type: "meal", domain: "food", occurredAt: "2026-03-04T08:00:00-05:00", payload: { title: "Eggs", items: [{ name: "Eggs", kcal: 140, proteinG: 12, carbsG: 1, fatG: 10 }] } };

function healthLines(root) {
  return execFileSync("sh", ["-c", `cat "${root}"/evidence/health/events/*.jsonl`], { encoding: "utf8" }).trim().split("\n").map((line) => JSON.parse(line));
}

test("log_health_event exists only on a door whose config enables it", async (t) => {
  const { server, url, museUrl } = await fixture({ healthLog: { source: "grok" } });
  t.after(() => server.close());
  const tokens = await grokTokens(url.origin);
  const grok = await connected(url, tokens.access_token);
  const muse = await connected(museUrl, MUSE_KEY);
  t.after(() => Promise.all([grok.close(), muse.close()]));

  // The only health tool is the write; there is no way to read events, totals or the index.
  assert.deepEqual((await grok.listTools()).tools.map((item) => item.name).sort(), ["get_context", "log_health_event", "propose_memory", "record_turn", "save_work", "stage_artifact"]);
  assert.equal((await muse.listTools()).tools.length, 5);
  await assert.rejects(muse.callTool({ name: "log_health_event", arguments: { operationId: "h-1", ...MEAL } }), /not found/);
});

test("a health event is created once, stamped with the door's source, and nothing is read back", async (t) => {
  const { root, server, url } = await fixture({ healthLog: { source: "grok" } });
  t.after(() => server.close());
  const client = await connected(url);
  t.after(() => client.close());
  const call = (arguments_) => client.callTool({ name: "log_health_event", arguments: arguments_ });

  const first = await call({ operationId: "meal-1", ...MEAL, source: "oura", externalId: "chosen-by-caller" });
  assert.deepEqual(Object.keys(first.structuredContent).sort(), ["id", "status"]);
  assert.equal(first.structuredContent.status, "created");
  const again = await call({ operationId: "meal-1", ...MEAL, payload: { ...MEAL.payload, title: "Changed" } });
  assert.deepEqual(again.structuredContent, { id: first.structuredContent.id, status: "exists" });
  const [stored, ...rest] = healthLines(root);
  assert.equal(rest.length, 0);
  assert.deepEqual([stored.source, stored.externalId, stored.payload.title], ["grok", "meal-1", "Eggs"]);

  // A private event is accepted; no response carries any entry's content.
  const secret = await call({ operationId: "private-1", domain: "private", type: "note", occurredAt: "2026-03-04T09:00:00-05:00", payload: { text: "marker-9f2c" } });
  assert.equal(secret.structuredContent.status, "created");
  for (const response of [first, again, secret]) {
    assert.doesNotMatch(JSON.stringify(response), /marker-9f2c|Eggs|kcal|payload/);
  }
  assert.equal(healthLines(root).length, 2);
});

test("a refusal from the health log comes back as a tool error with its message", async (t) => {
  const { root, server, url } = await fixture({ healthLog: { source: "grok" } });
  t.after(() => server.close());
  const client = await connected(url);
  t.after(() => client.close());
  const call = (arguments_) => client.callTool({ name: "log_health_event", arguments: arguments_ });

  const unknown = await call({ operationId: "bad-1", ...MEAL, domain: "mood" });
  assert.equal(unknown.isError, true);
  assert.match(unknown.content[0].text, /^domain must be one of /);
  const future = await call({ operationId: "bad-2", ...MEAL, occurredAt: "2999-01-01T00:00:00Z" });
  assert.match(future.content[0].text, /in the future/);
  assert.equal(execFileSync("sh", ["-c", `ls "${root}"/evidence/health/events 2>/dev/null | grep -c jsonl || true`], { encoding: "utf8" }).trim(), "0");
});

test("a door corrects only its own entries", async (t) => {
  const { root, server, url } = await fixture({ healthLog: { source: "grok" } });
  t.after(() => server.close());
  const client = await connected(url);
  t.after(() => client.close());
  const call = (arguments_) => client.callTool({ name: "log_health_event", arguments: arguments_ });

  const other = JSON.parse(execFileSync("python3", [HEALTH_PY, "add"], { encoding: "utf8", input: JSON.stringify({ domain: "weight", type: "weigh_in", occurredAt: "2026-03-04T07:00:00-05:00", source: "scale", externalId: "w1", payload: { weightKg: 80 } }), env: { ...process.env, HUMANWARE_DATA_ROOT: root } })).entry;
  const mine = await call({ operationId: "meal-1", ...MEAL });
  const revised = await call({ operationId: "meal-1-fix", ...MEAL, payload: { ...MEAL.payload, title: "Eggs and toast" }, supersedes: mine.structuredContent.id });
  assert.deepEqual(revised.structuredContent, { id: mine.structuredContent.id, status: "revised" });
  assert.equal(healthLines(root).at(-1).payload.title, "Eggs and toast");
  const repeated = await call({ operationId: "meal-1-fix", ...MEAL, payload: { ...MEAL.payload, title: "Eggs and toast" }, supersedes: mine.structuredContent.id });
  assert.deepEqual(repeated.structuredContent, { id: mine.structuredContent.id, status: "exists" });
  assert.equal(healthLines(root).length, 3, "an identical correction adds no second revision");

  const refused = await call({ operationId: "w-fix", domain: "weight", type: "weigh_in", occurredAt: "2026-03-04T07:00:00-05:00", payload: { weightKg: 1 }, supersedes: other.id });
  assert.equal(refused.isError, true);
  assert.equal(refused.content[0].text, `no entry ${other.id}`);
  assert.equal(healthLines(root).length, 3, "the other source's entry was not touched");
});

test("a health log source must be a valid label no other door uses", () => {
  const bad = testConfig();
  bad.clients[0].healthLog = { source: "Grok Bot" };
  assert.throws(() => validateConfig(bad), /healthLog.source is invalid/);
  const shared = testConfig();
  shared.clients[0].healthLog = { source: "grok" };
  shared.clients[1].healthLog = { source: "grok" };
  assert.throws(() => validateConfig(shared), /duplicate client healthSource/);
});

test("rejects a client without credentials and a shared mount path", () => {
  const bare = testConfig();
  delete bare.clients[1].keyEnv;
  assert.throws(() => validateConfig(bare), /needs oauth or keyEnv/);
  const shared = testConfig();
  shared.clients[1].mountPath = "/grok";
  assert.throws(() => validateConfig(shared), /duplicate client mountPath/);
  const reserved = testConfig();
  reserved.clients[1].keyEnv = "GROK_MCP_TOKEN";
  assert.throws(() => validateConfig(reserved), /keyEnv is invalid/);
});

test("CLI starts through a stable runtime symlink", { timeout: 10000 }, async (t) => {
  const { root, server, config } = await fixture();
  t.after(() => server.close());
  const configPath = join(root, "config.json");
  await writeFile(configPath, JSON.stringify(config));
  const entry = join(root, "current-server.mjs");
  await symlink(new URL("./server.mjs", import.meta.url), entry);
  const child = spawn(process.execPath, [entry], { env: { ...process.env,
    GROK_MCP_CONFIG_PATH: configPath, HUMANWARE_DATA_ROOT: root,
    GROK_MCP_TOKEN: TOKEN, GROK_MCP_OWNER_PASSWORD: OWNER_PASSWORD, MUSE_MCP_KEY: MUSE_KEY,
  }, stdio: ["ignore", "ignore", "pipe"] });
  t.after(() => child.kill());
  await new Promise((resolve, reject) => {
    let output = "";
    child.on("error", reject);
    child.on("exit", code => reject(new Error(`CLI exited before listening: ${code}: ${output}`)));
    child.stderr.on("data", chunk => {
      output += chunk;
      if (output.includes("grok-mcp listening on")) resolve();
    });
  });
});

test("a running bridge outlives the build it started from", { timeout: 20000 }, async (t) => {
  // The runtime layout: builds side by side, `current` pointing at one, the service started through `current`.
  const { root, server, config } = await fixture({ capture: true, healthLog: { source: "grok" } });
  server.close();
  const source = new URL("../../", import.meta.url).pathname;
  const base = await mkdtemp(join(tmpdir(), "humanware-runtime-"));
  t.after(() => rm(base, { recursive: true, force: true }));
  const build = async (name) => {
    for (const part of ["services/grok-mcp", "services/voice-intake", "ops/health"]) await cp(join(source, part), join(base, name, "framework", part), { recursive: true });
  };
  await build("build-1");
  const current = join(base, "current");
  await symlink(join(base, "build-1"), current);
  const configPath = join(root, "grok-mcp.json");
  await mkdir(join(root, "voice-intake"));
  await writeFile(join(root, "voice-intake/config.json"), "{}");
  const port = await freePort();
  await writeFile(configPath, JSON.stringify({ ...config, listen: `127.0.0.1:${port}` }));
  const child = spawn(process.execPath, [join(current, "framework/services/grok-mcp/server.mjs")], { env: { PATH: process.env.PATH,
    HUMANWARE_RUNTIME_ROOT: current, HUMANWARE_TIME_ZONE: "America/New_York", GROK_MCP_CONFIG_PATH: configPath, HUMANWARE_DATA_ROOT: root,
    GROK_MCP_TOKEN: TOKEN, GROK_MCP_OWNER_PASSWORD: OWNER_PASSWORD, MUSE_MCP_KEY: MUSE_KEY,
  }, stdio: ["ignore", "ignore", "pipe"] });
  t.after(() => child.kill());
  await new Promise((resolve, reject) => {
    child.on("exit", (code) => reject(new Error(`exited ${code}`)));
    child.stderr.on("data", (chunk) => String(chunk).includes("listening on") && resolve());
  });

  // A later deploy repoints `current` and prunes the first build before any tool has been used.
  await build("build-2");
  await rm(current);
  await symlink(join(base, "build-2"), current);
  await rm(join(base, "build-1"), { recursive: true });

  const muse = await connected(new URL(`http://127.0.0.1:${port}/muse`), MUSE_KEY);
  const grok = await connected(new URL(`http://127.0.0.1:${port}/grok`));
  t.after(() => Promise.all([muse.close(), grok.close()]));
  const captured = await muse.callTool({ name: "capture", arguments: { context: "place", capturedAt: "2026-01-02T12:00:00-05:00", note: "The good bakery" } });
  assert.equal(captured.structuredContent?.status, "accepted", captured.content[0].text);
  const logged = await grok.callTool({ name: "log_health_event", arguments: { operationId: "meal-1", ...MEAL } });
  assert.equal(logged.structuredContent?.status, "created", logged.content[0].text);
});

test("capture is scoped, keeps photo and words together and retries once", async t => {
    const { root, server, museUrl, url } = await fixture({ capture: true });
  t.after(() => server.close());
  const muse = await connected(museUrl, MUSE_KEY);
  const grok = await connected(url);
  t.after(() => Promise.all([muse.close(), grok.close()]));
  assert.equal((await grok.listTools()).tools.some(tool => tool.name === "capture"), false);
  const photo = Buffer.alloc(1024 * 1024, 1);
  photo.set([255, 216, 255]);
  const args = { context: "meal", capturedAt: "2026-01-02T12:00:00-05:00", note: "half", place: "Cafe",
    latitude: 42, longitude: -71, photoBase64: photo.toString("base64") };
  const send = changes => muse.callTool({name:"capture", arguments: {...args,...changes}});
  for (const invalid of [{photoBase64:"JVBERi0="}, {photoBase64:undefined,note:undefined}, {context:"works"}, {longitude:undefined}]) {
    assert.ok((await send(invalid)).isError);
  }
  const first = (await send({})).structuredContent;
  assert.equal(first.status, "accepted");
  assert.deepEqual((await send({})).structuredContent, {...first, status:"duplicate"});
  const store = new Store(join(root,"working/projects/voice-intake/captures.sqlite3"));
  t.after(() => store.db.close());
  const [row] = store.open();
  assert.equal(store.open().length,1);
  assert.equal(row.note,"half");
  assert.equal(row.location_label,"Cafe");
  assert.equal(row.latitude,42);
  assert.equal(row.token_id,"mcp:muse");
  assert.deepEqual(await readFile(row.evidence_path),photo);
  const slack = new SlackPoster({token:"bot",userToken:"owner"});
  const intake = new VoiceIntake({slack});
  assert.equal(intake.poster(row).userToken,undefined);
  assert.equal(intake.poster({}).userToken,"owner");
  assert.equal((await send({photoBase64:undefined,context:"place"})).structuredContent.status,"accepted");
});

test("a connector's captures are capped by the hour, even when sent at once, and a refused one leaves nothing", async (t) => {
  const { root, server, museUrl } = await fixture({ capture: true });
  t.after(() => server.close());
  const muse = await connected(museUrl, MUSE_KEY);
  t.after(() => muse.close());
  const send = (n) => muse.callTool({ name: "capture", arguments: { context: "general", capturedAt: "2026-01-02T12:00:00-05:00", note: `note ${n}` } });
  const answers = await Promise.all(Array.from({ length: 35 }, (_, n) => send(n)));
  assert.equal(answers.filter((answer) => answer.structuredContent?.status === "accepted").length, 30);
  const refused = answers.filter((answer) => answer.isError);
  assert.equal(refused.length, 5);
  for (const answer of refused) assert.match(answer.content[0].text, /^capture limit reached: 30 an hour/);

  const store = new Store(join(root, "working/projects/voice-intake/captures.sqlite3"));
  t.after(() => store.close());
  assert.equal(store.open().length, 30, "a refused capture creates no row");
  const files = execFileSync("sh", ["-c", `find "${root}/evidence/voice/captures" -type f | wc -l`], { encoding: "utf8" });
  assert.equal(Number(files), 60, "and no evidence: two files for each saved one");

  const saved = answers.findIndex((answer) => !answer.isError);
  assert.equal((await send(saved)).structuredContent.status, "duplicate", "a retry of a saved capture is answered at the cap");
  store.db.prepare("UPDATE voice_captures SET received_at=? WHERE id=?").run(new Date(Date.now() - 3_700_000).toISOString(), answers[saved].structuredContent.captureId);
  assert.equal((await send(99)).structuredContent?.status, "accepted", "the hour rolls");
});

// A stand-in for the health writer that records what the bridge sends it; the real one is exercised below.
async function fakeHealthWriter(t, root) {
  const runtime = join(root, "fake-runtime");
  await mkdir(join(runtime, "framework/ops/health"), { recursive: true });
  const calls = join(root, "writer-calls.jsonl");
  await writeFile(join(runtime, "framework/ops/health/health.py"), [
    "import json, os, sys",
    `open(${JSON.stringify(calls)}, "a").write(json.dumps({"argv": sys.argv[1:], "event": json.load(sys.stdin)}) + "\\n")`,
    'print(json.dumps({"status": "created", "entry": {"id": "meal-fake"}}))',
  ].join("\n"));
  process.env.HUMANWARE_RUNTIME_ROOT = runtime;
  t.after(() => { delete process.env.HUMANWARE_RUNTIME_ROOT; });
  return () => execFileSync("sh", ["-c", `cat "${calls}" 2>/dev/null || true`], { encoding: "utf8" }).trim().split("\n").filter(Boolean).map((line) => JSON.parse(line));
}

const MUSE_MEAL = { title: "Eggs and toast", confidence: "medium", assumptions: "one teaspoon of butter", items: [
  { name: "Scrambled eggs", amount: "2 large", kcal: 180, proteinG: 12.6, carbsG: 1.2, fatG: 13.4, sodiumMg: 190 },
  { name: "Sourdough toast", amount: "1 slice", kcal: 120, proteinG: 4, carbsG: 23, fatG: 1 }] };
const hourAgo = () => new Date(Date.now() - 3_600_000).toISOString();

test("a Muse meal capture is written once to the health writer as Muse's report, and a bad one writes nothing", async (t) => {
  const { root, server, museUrl, url } = await fixture({ capture: true });
  t.after(() => server.close());
  const writes = await fakeHealthWriter(t, root);
  const muse = await connected(museUrl, MUSE_KEY);
  const grok = await connected(url);
  t.after(() => Promise.all([muse.close(), grok.close()]));
  const capturedAt = hourAgo();
  const send = (changes = {}, meal = MUSE_MEAL) => muse.callTool({ name: "capture", arguments: { context: "meal", capturedAt, note: "breakfast", meal, ...changes } });

  const first = await send();
  assert.deepEqual(first.structuredContent.meal, { id: "meal-fake", status: "created" }, first.content[0].text);
  const [call] = writes();
  assert.deepEqual(call.argv, ["add"]);
  assert.equal(call.event.source, "muse");
  assert.equal(call.event.externalId, first.structuredContent.captureId);
  assert.deepEqual([call.event.domain, call.event.type, call.event.occurredAt], ["food", "meal", capturedAt]);
  assert.equal(call.event.payload.model, "Muse (reported)");
  assert.equal(call.event.payload.items.length, 2);
  assert.equal("source" in call.event.payload || "externalId" in call.event.payload, false, "provenance comes from the bridge, not the caller");

  await send();
  assert.equal(writes().length, 2, "a retry reaches the writer with the same key, which answers exists");
  assert.equal(writes()[1].event.externalId, call.event.externalId);

  const bad = [
    [{}, { ...MUSE_MEAL, items: [] }], [{}, { ...MUSE_MEAL, confidence: "certain" }], [{}, { ...MUSE_MEAL, extra: 1 }],
    [{}, { ...MUSE_MEAL, title: "" }], [{}, { ...MUSE_MEAL, items: [{ name: "x", kcal: -1, proteinG: 0, carbsG: 0, fatG: 0 }] }],
    [{}, { ...MUSE_MEAL, items: [{ name: "x", kcal: 20_000, proteinG: 0, carbsG: 0, fatG: 0 }] }],
    [{}, { ...MUSE_MEAL, items: [{ name: "x", kcal: "100", proteinG: 0, carbsG: 0, fatG: 0 }] }],
    [{}, { ...MUSE_MEAL, items: [{ name: "x", kcal: 100, proteinG: 0, carbsG: 0 }] }],
    [{}, { ...MUSE_MEAL, items: [{ name: "x", kcal: 100, proteinG: 0, carbsG: 0, fatG: 0, food: "mine", parts: [] }] }],
    [{}, { ...MUSE_MEAL, items: Array.from({ length: 41 }, () => MUSE_MEAL.items[0]) }],
    [{ context: "journal" }, MUSE_MEAL], [{ capturedAt: new Date(Date.now() + 3_600_000).toISOString() }, MUSE_MEAL],
    [{ capturedAt: new Date(Date.now() - 400 * 86_400_000).toISOString() }, MUSE_MEAL],
  ];
  for (const [changes, meal] of bad) assert.ok((await send(changes, meal)).isError, JSON.stringify(changes) + JSON.stringify(meal).slice(0, 80));
  assert.equal(writes().length, 2, "no invalid meal reached the writer");
  const store = new Store(join(root, "working/projects/voice-intake/captures.sqlite3"));
  t.after(() => store.close());
  assert.equal(store.open().length, 1, "and none left a capture behind");

  assert.equal((await send({ meal: undefined, note: "plain" })).structuredContent.meal, undefined, "a capture with no meal never calls the writer");
  assert.equal(writes().length, 2);
  assert.ok((await grok.listTools()).tools.every((tool) => tool.name !== "capture"), "only a capture door takes a meal");
});

test("a meal over the hourly cap is refused with its capture and is not written", async (t) => {
  const { root, server, museUrl } = await fixture({ capture: true });
  t.after(() => server.close());
  const writes = await fakeHealthWriter(t, root);
  const muse = await connected(museUrl, MUSE_KEY);
  t.after(() => muse.close());
  const capturedAt = hourAgo();
  const send = (n) => muse.callTool({ name: "capture", arguments: { context: "meal", capturedAt, note: `meal ${n}`, meal: MUSE_MEAL } });
  const answers = await Promise.all(Array.from({ length: 33 }, (_, n) => send(n)));
  assert.equal(answers.filter((answer) => !answer.isError).length, 30);
  for (const answer of answers.filter((answer) => answer.isError)) assert.match(answer.content[0].text, /^capture limit reached: 30 an hour/);
  assert.equal(writes().length, 30);
});

test("a meal the writer refuses is reported with the capture id, without paths, and a retry logs it once", async (t) => {
  const { root, server, museUrl } = await fixture({ capture: true });
  t.after(() => server.close());
  process.env.HUMANWARE_RUNTIME_ROOT = join(root, "absent");
  t.after(() => { delete process.env.HUMANWARE_RUNTIME_ROOT; });
  const muse = await connected(museUrl, MUSE_KEY);
  t.after(() => muse.close());
  const arguments_ = { context: "meal", capturedAt: hourAgo(), note: "lunch", meal: MUSE_MEAL };
  const failed = await muse.callTool({ name: "capture", arguments: arguments_ });
  assert.ok(failed.isError);
  assert.match(failed.content[0].text, /^capture [0-9a-f-]+ is saved but its meal was not logged: the health log could not be written; retry unchanged$/);
  assert.equal(failed.content[0].text.includes(root), false);
});

test("the real health writer files a Muse meal as a food event the meal log reads, once", async (t) => {
  const { root, server, museUrl } = await fixture({ capture: true });
  t.after(() => server.close());
  delete process.env.HUMANWARE_RUNTIME_ROOT;
  const muse = await connected(museUrl, MUSE_KEY);
  t.after(() => muse.close());
  const arguments_ = { context: "meal", capturedAt: hourAgo(), note: "dinner", meal: { ...MUSE_MEAL, kind: "snack" } };
  const [one, two] = [await muse.callTool({ name: "capture", arguments: arguments_ }), await muse.callTool({ name: "capture", arguments: arguments_ })];
  assert.equal(one.structuredContent.meal.status, "created", one.content[0].text);
  assert.equal(two.structuredContent.meal.status, "exists");
  assert.equal(two.structuredContent.meal.id, one.structuredContent.meal.id);
  const [stored, ...rest] = healthLines(root);
  assert.equal(rest.length, 0);
  assert.deepEqual([stored.domain, stored.type, stored.source, stored.externalId], ["food", "snack", "muse", one.structuredContent.captureId]);
  const day = JSON.parse(execFileSync("/usr/bin/python3", [new URL("../../ops/meals/meals.py", import.meta.url).pathname, "--tz", "UTC", "day", stored.day],
    { encoding: "utf8", env: { PATH: "/usr/bin:/bin", HUMANWARE_DATA_ROOT: root } }));
  assert.equal(day.count, 1);
  assert.equal(day.entries[0].title, "Eggs and toast");
  assert.equal(day.totals.kcal, 300);
  assert.equal(day.entries[0].estimator.model, "Muse (reported)");
});

test("a capture door's id is its meal source, so no other door may share it", () => {
  const shared = testConfig();
  shared.clients[1].capture = true;
  shared.clients[0].healthLog = { source: "muse" };
  assert.throws(() => validateConfig(shared), /duplicate client healthSource: muse/);
});

test("a key-holding app's oversize batch is refused before any call runs", async (t) => {
  const { root, server, url, museUrl } = await fixture({ capture: true });
  t.after(() => server.close());
  const batch = (length) => JSON.stringify(Array.from({ length }, (_, n) => ({ jsonrpc: "2.0", id: n, method: "tools/call", params: { name: "capture", arguments: { context: "general", capturedAt: "2026-01-02T12:00:00-05:00", note: `note ${n}` } } })));
  const post = (to, key, body) => fetch(to, { method: "POST", headers: { Authorization: `Bearer ${key}`, "Content-Type": "application/json", Accept: "application/json, text/event-stream" }, body });
  const over = await post(museUrl, MUSE_KEY, batch(11));
  assert.equal(over.status, 400);
  assert.match((await over.json()).error.message, /at most 10/);
  assert.equal((await post(museUrl, MUSE_KEY, "{not json")).status, 400);
  const within = await post(museUrl, MUSE_KEY, batch(10));
  assert.equal(within.status, 200);
  await within.text();
  const store = new Store(join(root, "working/projects/voice-intake/captures.sqlite3"));
  t.after(() => store.close());
  assert.equal(store.open().length, 10);
  const grok = await post(url, TOKEN, JSON.stringify(Array.from({ length: 11 }, (_, id) => ({ jsonrpc: "2.0", id, method: "tools/list" }))));
  assert.equal(grok.status, 200, "an app that signs in keeps its behavior");
  await grok.text();
});

test("an unexpected failure says nothing about the host", async (t) => {
  const { root, server, url, museUrl } = await fixture({ capture: true, healthLog: { source: "grok" } });
  t.after(() => server.close());
  const muse = await connected(museUrl, MUSE_KEY);
  const grok = await connected(url);
  t.after(() => Promise.all([muse.close(), grok.close()]));
  await rm(join(root, "current/memory/index.md"));
  await writeFile(join(root, "working"), "a file where a directory belongs");
  await writeFile(join(root, "evidence"), "likewise");
  t.mock.method(console, "error", () => {});
  process.env.HUMANWARE_RUNTIME_ROOT = join(root, "absent");
  t.after(() => { delete process.env.HUMANWARE_RUNTIME_ROOT; });
  const turn = { operationId: "o-1", conversationId: "c-1" };
  const answers = [
    await muse.callTool({ name: "get_context", arguments: {} }),
    await muse.callTool({ name: "record_turn", arguments: { ...turn, userText: "a", assistantText: "b" } }),
    await muse.callTool({ name: "save_work", arguments: { ...turn, title: "a", content: "b" } }),
    await muse.callTool({ name: "capture", arguments: { context: "general", capturedAt: "2026-01-02T12:00:00-05:00", note: "a" } }),
    await grok.callTool({ name: "log_health_event", arguments: { operationId: "h-1", ...MEAL } }),
  ];
  for (const answer of answers) {
    assert.equal(answer.isError, true);
    assert.match(answer.content[0].text, /^(the bridge could not complete this call|the health log could not be written)$/);
  }
  const refused = await muse.callTool({ name: "get_context", arguments: { sections: ["nope"] } });
  assert.equal(refused.content[0].text, "unknown context sections: nope", "a refusal written for the caller still reaches it");
});

test("a malformed URL is answered 400 and the bridge keeps serving", { timeout: 5000 }, async (t) => {
  const { server, url } = await fixture();
  t.after(() => server.close());
  const status = await new Promise((resolve, reject) => {
    const socket = connect(Number(url.port), "127.0.0.1", () => socket.write("GET // HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"));
    t.after(() => socket.destroy());
    let answer = "";
    socket.on("data", (chunk) => { answer += chunk; });
    socket.on("end", () => resolve(answer.split("\r\n")[0]));
    socket.on("error", reject);
  });
  assert.equal(status, "HTTP/1.1 400 Bad Request");
  assert.equal((await fetch(`${url.origin}/health`)).status, 200);
});
