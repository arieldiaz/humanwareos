import { createHash, createHmac, randomBytes, timingSafeEqual } from "node:crypto";
import { createServer } from "node:http";
import { readFile, realpath } from "node:fs/promises";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import { toNodeHandler, hostHeaderValidation, originValidation } from "@modelcontextprotocol/node";
import { createMcpHandler, McpServer } from "@modelcontextprotocol/server";
import * as z from "zod/v4";

import { Store, VoiceIntake, itemType } from "../voice-intake/intake.mjs";
import { Bridge, Refusal, validateConfig } from "./bridge.mjs";

const RUNTIME_ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "../../..");
const DEFAULT_CONFIG = resolve(RUNTIME_ROOT, "config/services/grok-mcp.json");
const MAX_PHOTO = 8 * 1024 * 1024;
const MAX_REQUEST_BYTES = 1_048_576;
// What one connector may send once its key is accepted.
const CAPTURES_PER_HOUR = 30;
const MAX_BATCH = 10;
const IDENTIFIER = z.string().min(1).max(128).regex(/^[A-Za-z0-9][A-Za-z0-9._:-]*$/);
const CONVERSATION = z.string().min(1).max(512);
// A meal estimate a connector reports: the same fields and ceilings the health writer enforces, and nothing else.
const grams = z.number().min(0).max(2_000);
const MEAL_ITEM = z.strictObject({
  name: z.string().trim().min(1).max(120), amount: z.string().trim().min(1).max(120).optional(),
  kcal: z.number().min(0).max(10_000), proteinG: grams, carbsG: grams, fatG: grams,
  fiberG: grams.optional(), sugarG: grams.optional(), saturatedFatG: grams.optional(), alcoholG: grams.optional(),
  sodiumMg: z.number().min(0).max(50_000).optional(), caffeineMg: z.number().min(0).max(5_000).optional(), waterMl: z.number().min(0).max(10_000).optional(),
});
const MEAL = z.strictObject({
  title: z.string().trim().min(1).max(120), kind: z.enum(["meal", "snack", "drink"]).optional(),
  confidence: z.enum(["low", "medium", "high"]), assumptions: z.string().trim().min(1).max(600).optional(),
  items: z.array(MEAL_ITEM).min(1).max(40),
});
const TIMESTAMP = z.string().max(64).refine((value) => !Number.isNaN(Date.parse(value)), "must be an ISO-8601 timestamp").optional();

function result(value) {
  return {
    content: [{ type: "text", text: JSON.stringify(value, null, 2) }],
    structuredContent: value,
  };
}

function tool(handler) {
  return async (input) => {
    try {
      return result(await handler(input));
    } catch (error) {
      if (!(error instanceof Refusal)) console.error(`grok-mcp tool failed: ${error instanceof Error ? error.message : "unknown error"}`);
      return { isError: true, content: [{ type: "text", text: error instanceof Refusal ? error.message : "the bridge could not complete this call" }] };
    }
  };
}

export function buildMcpServer(bridge) {
  const { label } = bridge.client;
  const server = new McpServer(
    { name: "humanware-connect", version: "0.2.0" },
    { instructions: "Use only the smallest context needed. Writes are append-only or staged, idempotent by operationId, and never edit current memory or publish artifacts." },
  );

  server.registerTool(
    "get_context",
    {
      description: "Read the configured Tier 2 Humanware current-context projections. Request only the sections needed for the task.",
      inputSchema: z.object({ sections: z.array(z.string().min(1).max(64)).max(8).optional() }),
      annotations: { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false },
    },
    tool((input) => bridge.getContext(input)),
  );

  server.registerTool(
    "record_turn",
    {
      description: `Append one substantive ${label} exchange to raw Humanware evidence. Call after a durable decision or meaningful work result, not pleasantries. Reuse operationId on retry.`,
      inputSchema: z.object({
        operationId: IDENTIFIER,
        conversationId: CONVERSATION,
        userText: z.string().min(1).max(100_000),
        assistantText: z.string().min(1).max(100_000),
        occurredAt: TIMESTAMP,
      }),
      annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false },
    },
    tool((input) => bridge.recordTurn(input)),
  );

  server.registerTool(
    "save_work",
    {
      description: `Save a durable draft or result in the ${label} integration workspace. This does not promote it to memory or publish it.`,
      inputSchema: z.object({
        operationId: IDENTIFIER,
        conversationId: CONVERSATION,
        title: z.string().min(1).max(200),
        content: z.string().min(1).max(250_000),
        createdAt: TIMESTAMP,
      }),
      annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false },
    },
    tool((input) => bridge.saveWork(input)),
  );

  server.registerTool(
    "propose_memory",
    {
      description: "Append a memory proposal as evidence for later human/agent curation. This never edits the current memory projection.",
      inputSchema: z.object({
        operationId: IDENTIFIER,
        conversationId: CONVERSATION,
        subject: z.string().min(1).max(300),
        facts: z.array(z.string().min(1).max(10_000)).min(1).max(20),
        sources: z.array(z.string().min(1).max(2_000)).max(20).optional(),
        observedAt: TIMESTAMP,
      }),
      annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false },
    },
    tool((input) => bridge.proposeMemory(input)),
  );

  server.registerTool(
    "stage_artifact",
    {
      description: "Stage a safe text artifact candidate for Humanware review. This does not promote or publish the artifact.",
      inputSchema: z.object({
        operationId: IDENTIFIER,
        conversationId: CONVERSATION,
        project: z.string().min(1).max(80).regex(/^[a-z0-9]+(?:-[a-z0-9]+)*$/),
        title: z.string().min(1).max(200),
        content: z.string().min(1).max(500_000),
        createdAt: TIMESTAMP,
      }),
      annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false },
    },
    tool((input) => bridge.stageArtifact(input)),
  );

  if (bridge.client.capture === true) {
    server.registerTool("capture", {
      description: "Submit one photo and/or dictated note. Use meal for food consumed. Encode the actual photo programmatically as standard base64 without a data URI (8 MiB max). Retry unchanged including timestamp. A receipt means saved for the owner to see. To also add a meal to the owner's meal log, set context meal and send meal with your own estimate: title, confidence, and every food or drink as an item with kcal, proteinG, carbsG, fatG. It is logged as reported by ${label}, once per capture.",
      inputSchema: {
        context: z.enum(["meal", "journal", "place", "general"]),
        capturedAt: z.iso.datetime({ offset: true }),
        note: z.string().trim().min(1).max(20000).optional(),
        photoBase64: z.string().min(1).max(4 * Math.ceil(MAX_PHOTO / 3)).optional(),
        place: z.string().trim().min(1).max(100).optional(),
        latitude: z.number().min(-90).max(90).optional(),
        longitude: z.number().min(-180).max(180).optional(),
        meal: MEAL.optional(),
      },
    }, tool(async ({ context, capturedAt, note, photoBase64, place, latitude, longitude, meal }) => {
      if (!note && !photoBase64) throw new Refusal("photo or note required");
      if ((latitude == null) !== (longitude == null)) throw new Refusal("send both coordinates");
      if (meal) {
        // Refused before anything is saved, so a capture and its meal are never half-accepted for a reason known now.
        if (context !== "meal") throw new Refusal("a meal estimate needs context meal");
        const age = Date.now() - Date.parse(capturedAt);
        if (age < -300_000) throw new Refusal("capturedAt is in the future");
        if (age > 366 * 86_400_000) throw new Refusal("capturedAt is more than a year ago");
      }
      const source = "mcp:" + bridge.client.id;
      const form = new FormData();
      const fields = { context, capturedAt, note, locationName: place, latitude, longitude,
        deviceName: label, deviceModel: source, client: source };
      for (const [key, value] of Object.entries(fields)) if (value != null) form.set(key, String(value));
      if (photoBase64) {
        const bytes = Buffer.from(photoBase64, "base64");
        const type = itemType(bytes);
        if (bytes.length > MAX_PHOTO || bytes.toString("base64") !== photoBase64 || type?.kind !== "photo") {
          throw new Refusal("invalid photo");
        }
        form.set("file", new Blob([bytes]), "capture." + type.ext);
      }
      // Only enqueue. The existing intake worker owns all downstream effects.
      const config = bridge.intakeConfig;
      const dir = config.dataDir ?? resolve(bridge.dataRoot, "working/projects/voice-intake");
      const evidenceRoot = config.evidenceRoot ?? resolve(bridge.dataRoot, "evidence/voice/captures");
      const store = new Store(resolve(dir, "captures.sqlite3"));
      let accepted;
      try {
        const intake = new VoiceIntake({ store, config, evidenceRoot });
        accepted = await intake.accept(form, { tokenId: source, hourlyLimit: CAPTURES_PER_HOUR });
      } catch (error) {
        if (error.status === 429) throw new Refusal(`capture limit reached: ${CAPTURES_PER_HOUR} an hour; this one was not saved, retry it later`);
        throw error.status ? new Refusal(error.message) : error;
      } finally {
        store.db.close();
      }
      if (!meal) return accepted;
      // The capture is saved and under the hourly cap; the meal goes to the health log's own writer, once per capture.
      try {
        return { ...accepted, meal: await bridge.logCaptureMeal({ captureId: accepted.captureId, capturedAt, meal }) };
      } catch (error) {
        const reason = error instanceof Refusal ? error.message : "the health log could not be written";
        throw new Refusal(`capture ${accepted.captureId} is saved but its meal was not logged: ${reason}; retry unchanged`);
      }
    }));
  }

  if (bridge.client.healthLog) {
    server.registerTool(
      "log_health_event",
      {
        description: `Append one event the owner reports to their health log: a meal, drink, reading, workout, check-in, sensation, medication or fast. Call once per event with a unique operationId; a retry with the same operationId changes nothing. This is write-only: it returns the entry id and status, and nothing in the log can be read back through ${label}. To correct an event you logged, send the corrected event with supersedes set to the id returned for it.`,
        inputSchema: z.object({
          operationId: IDENTIFIER,
          domain: z.string().min(1).max(40).describe("food, sleep, readiness, activity, heart, weight, body_measurement, blood_pressure, workout, checkin, sensation, medication, fast or private"),
          type: z.string().min(1).max(40).describe("lowercase name within the domain, such as meal, drink, reading, session or note"),
          occurredAt: z.string().min(1).max(64).describe("when it happened, ISO 8601 with a UTC offset, never in the future"),
          payload: z.record(z.string(), z.unknown()),
          privacy: z.string().max(16).optional(),
          note: z.string().max(2_000).optional(),
          supersedes: IDENTIFIER.optional(),
        }),
        annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false },
      },
      tool((input) => bridge.logHealthEvent(input)),
    );
  }
  return server;
}

// A key-holding app's JSON-RPC batch is refused whole when it is over the cap, before any of its calls run.
function batchLimited(handler) {
  return {
    fetch: async (request, options) => {
      const parsedBody = await request.clone().json().catch(() => undefined);
      if (Array.isArray(parsedBody) && parsedBody.length > MAX_BATCH) {
        return Response.json({ jsonrpc: "2.0", id: null, error: { code: -32600, message: `a batch may hold at most ${MAX_BATCH} messages` } }, { status: 400 });
      }
      return handler.fetch(request, { ...options, parsedBody });
    },
  };
}

function secureEqual(actual, expected) {
  const left = Buffer.from(actual);
  const right = Buffer.from(expected);
  return left.length === right.length && timingSafeEqual(left, right);
}

function base64url(value) {
  return Buffer.from(value).toString("base64url");
}

function signedToken(claims, signingKey) {
  const payload = base64url(JSON.stringify(claims));
  const signature = createHmac("sha256", signingKey).update(payload).digest("base64url");
  return `${payload}.${signature}`;
}

function verifySignedToken(value, signingKey, type) {
  if (typeof value !== "string") return false;
  const [payload, signature, extra] = value.split(".");
  if (!payload || !signature || extra) return false;
  const expected = createHmac("sha256", signingKey).update(payload).digest("base64url");
  if (!secureEqual(signature, expected)) return false;
  try {
    const claims = JSON.parse(Buffer.from(payload, "base64url").toString("utf8"));
    return claims.typ === type && typeof claims.aud === "string" && Number.isInteger(claims.exp) && claims.exp > Math.floor(Date.now() / 1000) ? claims : false;
  } catch {
    return false;
  }
}

// A token is issued for one door and is refused at every other.
function audience(client) {
  return `humanware-mcp:${client.id}`;
}

// The signing key opens every door for private acceptance; a door's own key and
// the access tokens issued for it open only that door.
function authorized(req, signingKey, door) {
  const header = Array.isArray(req.headers.authorization) ? req.headers.authorization[0] : req.headers.authorization;
  if (typeof header !== "string" || !header.startsWith("Bearer ")) return false;
  const value = header.slice(7);
  if (secureEqual(value, signingKey) || (door.key && secureEqual(value, door.key))) return true;
  const claims = verifySignedToken(value, signingKey, "access");
  return Boolean(claims) && claims.aud === audience(door.client);
}

function usableKey(value, signingKey) {
  return typeof value === "string" && value.length >= 32 && value !== signingKey ? value : null;
}

function html(value) {
  return String(value).replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;").replaceAll('"', "&quot;");
}

function formPage(params, label, error = "") {
  const hidden = [...params.entries()].map(([key, value]) => `<input type="hidden" name="${html(key)}" value="${html(value)}">`).join("");
  return `<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Authorize Humanware</title><style>body{font:16px/1.5 system-ui;background:#f5f5f3;color:#171715;margin:0}.card{max-width:440px;margin:10vh auto;padding:32px;background:white;border-radius:18px;box-shadow:0 12px 42px #0002}h1{margin-top:0}label{display:block;font-weight:650;margin:22px 0 8px}input[type=password]{box-sizing:border-box;width:100%;padding:12px;border:1px solid #aaa;border-radius:9px;font:inherit}button{margin-top:20px;padding:12px 18px;border:0;border-radius:9px;background:#171715;color:white;font-weight:650}.error{color:#a21b1b}</style></head><body><main class="card"><h1>Authorize ${html(label)}</h1><p>Allow ${html(label)} to use the bounded Humanware MCP tools.</p>${error ? `<p class="error">${html(error)}</p>` : ""}<form method="post">${hidden}<label for="password">Owner password</label><input id="password" name="password" type="password" autocomplete="current-password" required autofocus><button type="submit">Authorize</button></form></main></body></html>`;
}

function text(res, status, body, headers = {}) {
  const content = Buffer.from(body);
  res.writeHead(status, { "Cache-Control": "no-store", "Content-Type": "text/html; charset=utf-8", "Content-Length": String(content.length), "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'", "X-Content-Type-Options": "nosniff", ...headers });
  res.end(content);
}

async function readForm(req, maxBytes = 16_384) {
  const chunks = [];
  let size = 0;
  for await (const chunk of req) {
    size += chunk.length;
    if (size > maxBytes) throw new Error("request body too large");
    chunks.push(chunk);
  }
  return new URLSearchParams(Buffer.concat(chunks).toString("utf8"));
}

function redirectAllowed(raw, allowedHosts) {
  try {
    const url = new URL(raw);
    if (url.protocol !== "https:" || url.username || url.password || url.hash) return false;
    return allowedHosts.some((host) => url.hostname === host || url.hostname.endsWith(`.${host}`));
  } catch {
    return false;
  }
}

function validateAuthorization(params, oauth, client) {
  const scope = (params.get("scope") || oauth.scopes.join(" ")).split(/\s+/).filter(Boolean);
  if (params.get("response_type") !== "code" || !client) throw new Error("unsupported OAuth client or response type");
  if (!redirectAllowed(params.get("redirect_uri"), client.oauth.allowedRedirectHosts)) throw new Error("redirect_uri is not allowed");
  if (!params.get("state")) throw new Error("state is required");
  if (params.get("code_challenge_method") !== "S256" || !/^[A-Za-z0-9_-]{43,128}$/.test(params.get("code_challenge") ?? "")) throw new Error("PKCE S256 is required");
  if (scope.some((item) => !oauth.scopes.includes(item))) throw new Error("unsupported scope");
  return scope;
}

function json(res, status, body, headers = {}) {
  const content = Buffer.from(JSON.stringify(body));
  res.writeHead(status, {
    "Cache-Control": "no-store",
    "Content-Type": "application/json; charset=utf-8",
    "Content-Length": String(content.length),
    ...headers,
  });
  res.end(content);
}

export function createBridgeHttpServer({ config, dataRoot, token, ownerPassword, intakeConfig = {}, keys = {} }) {
  validateConfig(config);
  if (!dataRoot || !resolve(dataRoot).startsWith("/")) throw new Error("HUMANWARE_DATA_ROOT must be absolute");
  if (!token || token.length < 32) throw new Error("GROK_MCP_TOKEN must contain at least 32 characters");
  const oauth = config.oauth;
  const oauthClients = config.clients.filter((client) => client.oauth);
  if (oauthClients.length && (!ownerPassword || ownerPassword.length < 16)) throw new Error("GROK_MCP_OWNER_PASSWORD must contain at least 16 characters");
  const doors = new Map();
  for (const client of config.clients) {
    const bridge = new Bridge({ client, dataRoot });
    bridge.intakeConfig = intakeConfig;
    const handler = createMcpHandler(() => buildMcpServer(bridge));
    const key = usableKey(keys[client.id], token);
    // A missing key closes that door's key access and leaves the other doors serving.
    if (client.keyEnv && !key) console.error(`grok-mcp: ${client.keyEnv} is missing or too short; key access to ${client.mountPath} is closed`);
    doors.set(client.mountPath, { client, bridge, handler, key, nodeHandler: toNodeHandler(client.keyEnv ? batchLimited(handler) : handler, { maxRequestBodySize: client.capture === true ? 12 * MAX_REQUEST_BYTES : MAX_REQUEST_BYTES }) });
  }
  const publicHost = new URL(config.publicOrigin).hostname;
  const validateHost = hostHeaderValidation([publicHost, "localhost", "127.0.0.1", "[::1]"]);
  const validateOrigin = originValidation([publicHost, "localhost", "127.0.0.1", "[::1]"]);
  const codes = new Map();
  const issuer = config.publicOrigin.replace(/\/$/, "");
  const protectedMetadataPath = (client) => `/.well-known/oauth-protected-resource${client.mountPath}`;
  // The bare path answers for the first OAuth client, for apps that do not append the mount.
  const protectedMetadata = new Map(oauthClients.map((client) => [protectedMetadataPath(client), client]));
  if (oauthClients.length) protectedMetadata.set("/.well-known/oauth-protected-resource", oauthClients[0]);
  const oauthClient = (clientId) => oauthClients.find((client) => client.oauth.clientId === clientId);

  const server = createServer(async (req, res) => {
    if (!URL.canParse(req.url ?? "/", "http://localhost")) return json(res, 400, { error: "malformed URL" });
    const path = new URL(req.url ?? "/", "http://localhost").pathname;
    if (path === "/health" && req.method === "GET") {
      try {
        for (const door of doors.values()) await door.bridge.health();
        json(res, 200, { status: "ok", doors: Object.fromEntries([...doors.values()].map((door) => [door.client.id, { oauth: Boolean(door.client.oauth), key: Boolean(door.key) }])) });
      } catch {
        json(res, 503, { status: "unavailable" });
      }
      return;
    }
    if (!validateHost(req, res)) return;
    if (oauthClients.length && ["/.well-known/oauth-authorization-server", "/.well-known/openid-configuration"].includes(path) && req.method === "GET") {
      json(res, 200, { issuer, authorization_endpoint: `${issuer}${oauth.authorizePath}`, token_endpoint: `${issuer}${oauth.tokenPath}`, response_types_supported: ["code"], grant_types_supported: ["authorization_code", "refresh_token"], code_challenge_methods_supported: ["S256"], token_endpoint_auth_methods_supported: ["none"], scopes_supported: oauth.scopes });
      return;
    }
    if (protectedMetadata.has(path) && req.method === "GET") {
      json(res, 200, { resource: `${issuer}${protectedMetadata.get(path).mountPath}`, authorization_servers: [issuer], scopes_supported: oauth.scopes, bearer_methods_supported: ["header"] });
      return;
    }
    if (oauthClients.length && path === oauth.authorizePath && req.method === "GET") {
      const params = new URL(req.url ?? oauth.authorizePath, "http://localhost").searchParams;
      const client = oauthClient(params.get("client_id"));
      try {
        validateAuthorization(params, oauth, client);
        text(res, 200, formPage(params, client.label));
      } catch (error) {
        text(res, 400, formPage(params, client?.label ?? "this app", error instanceof Error ? error.message : "invalid authorization request"));
      }
      return;
    }
    if (oauthClients.length && path === oauth.authorizePath && req.method === "POST") {
      try {
        const params = await readForm(req);
        const client = oauthClient(params.get("client_id"));
        const scope = validateAuthorization(params, oauth, client);
        if (!secureEqual(params.get("password") ?? "", ownerPassword)) {
          params.delete("password");
          text(res, 401, formPage(params, client.label, "Incorrect owner password"));
          return;
        }
        const code = randomBytes(32).toString("base64url");
        codes.set(code, { client, redirectUri: params.get("redirect_uri"), codeChallenge: params.get("code_challenge"), scope, expires: Date.now() + 300_000 });
        const callback = new URL(params.get("redirect_uri"));
        callback.searchParams.set("code", code);
        callback.searchParams.set("state", params.get("state"));
        res.writeHead(302, { "Cache-Control": "no-store", Location: callback.toString() });
        res.end();
      } catch (error) {
        text(res, 400, formPage(new URLSearchParams(), "this app", error instanceof Error ? error.message : "authorization failed"));
      }
      return;
    }
    if (oauthClients.length && path === oauth.tokenPath && req.method === "POST") {
      try {
        const params = await readForm(req);
        const requestedClientId = params.get("client_id");
        if (requestedClientId && !oauthClient(requestedClientId)) throw new Error("invalid_client");
        const now = Math.floor(Date.now() / 1000);
        let client;
        let scope;
        if (params.get("grant_type") === "authorization_code") {
          const codeValue = params.get("code");
          const entry = codes.get(codeValue);
          codes.delete(codeValue);
          if (!entry || entry.expires < Date.now() || entry.redirectUri !== params.get("redirect_uri")) throw new Error("invalid_grant");
          const verifier = params.get("code_verifier") ?? "";
          const challenge = createHash("sha256").update(verifier).digest("base64url");
          if (!secureEqual(challenge, entry.codeChallenge)) throw new Error("invalid_grant");
          client = entry.client;
          scope = entry.scope;
        } else if (params.get("grant_type") === "refresh_token") {
          const claims = verifySignedToken(params.get("refresh_token"), token, "refresh");
          client = claims && oauthClients.find((candidate) => audience(candidate) === claims.aud);
          if (!client) throw new Error("invalid_grant");
          scope = claims.scope;
        } else {
          throw new Error("unsupported_grant_type");
        }
        if (requestedClientId && requestedClientId !== client.oauth.clientId) throw new Error("invalid_grant");
        const accessToken = signedToken({ typ: "access", aud: audience(client), scope, exp: now + 3600 }, token);
        const refreshToken = signedToken({ typ: "refresh", aud: audience(client), scope, exp: now + 15_552_000 }, token);
        json(res, 200, { access_token: accessToken, token_type: "Bearer", expires_in: 3600, refresh_token: refreshToken, scope: scope.join(" ") });
      } catch (error) {
        json(res, 400, { error: error instanceof Error ? error.message : "invalid_request" });
      }
      return;
    }
    const door = doors.get(path);
    if (!door) {
      json(res, 404, { error: "not found" });
      return;
    }
    if (!validateOrigin(req, res)) return;
    if (!authorized(req, token, door)) {
      const metadata = door.client.oauth ? `, resource_metadata="${issuer}${protectedMetadataPath(door.client)}"` : "";
      json(res, 401, { error: "unauthorized" }, { "WWW-Authenticate": `Bearer realm="humanware-mcp"${metadata}` });
      return;
    }
    try {
      await door.nodeHandler(req, res);
    } catch (error) {
      console.error(`grok-mcp request failed: ${error instanceof Error ? error.message : "unknown error"}`);
      if (!res.headersSent) json(res, 500, { error: "request failed" });
      else res.end();
    }
  });
  server.on("close", () => {
    for (const door of doors.values()) void door.handler.close();
  });
  return server;
}

export async function loadRuntime() {
  const configPath = process.env.GROK_MCP_CONFIG_PATH || DEFAULT_CONFIG;
  const config = validateConfig(JSON.parse(await readFile(configPath, "utf8")));
  const dataRoot = process.env.HUMANWARE_DATA_ROOT;
  const token = process.env.GROK_MCP_TOKEN;
  const ownerPassword = process.env.GROK_MCP_OWNER_PASSWORD;
  const keys = Object.fromEntries(config.clients.filter((client) => client.keyEnv).map((client) => [client.id, process.env[client.keyEnv]]));
  const intakeConfig = config.clients.some(client => client.capture === true)
    ? JSON.parse(await readFile(resolve(dirname(configPath), "voice-intake/config.json"), "utf8")) : {};
  return { config, dataRoot, token, ownerPassword, keys, intakeConfig };
}

if (process.argv[1] && await realpath(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const runtime = await loadRuntime();
  const [host, rawPort] = runtime.config.listen.split(":");
  const server = createBridgeHttpServer(runtime);
  server.listen(Number(rawPort), host, () => console.error(`grok-mcp listening on ${runtime.config.listen}`));
}
