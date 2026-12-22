import { spawn } from "node:child_process";
import { createHash } from "node:crypto";
import { appendFile, mkdir, open, readdir, readFile, rename, stat, writeFile } from "node:fs/promises";
import { dirname, join, relative, resolve, sep } from "node:path";

import { healthDir } from "../voice-intake/intake.mjs";

const SLUG = /^[a-z0-9]+(?:-[a-z0-9]+)*$/;
const ID = /^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$/;

// A message written for the caller. Any other error is logged here and answered generically: it may name a host path.
export class Refusal extends Error {}
export class OperationConflictError extends Refusal {}

const MOUNT = /^\/[a-z0-9]+(?:-[a-z0-9]+)*$/;
const ENV_NAME = /^[A-Z][A-Z0-9_]{2,63}$/;
const RESERVED_ENV = new Set(["GROK_MCP_TOKEN", "GROK_MCP_OWNER_PASSWORD"]);
const HEALTH_SOURCE = /^[a-z0-9][a-z0-9_-]{0,31}$/;
const ROOTS = ["workRoot", "memoryProposalRoot", "artifactStageRoot"];
const SESSION_SCHEMA = "humanware.connect-session.v1";

export function validateConfig(config) {
  if (config?.schemaVersion !== 2 || config?.id !== "grok-mcp") {
    throw new Error("grok-mcp config must have schemaVersion 2 and id grok-mcp");
  }
  if (!/^127\.0\.0\.1:\d{1,5}$/.test(config.listen ?? "")) {
    throw new Error("grok-mcp listen must be a 127.0.0.1 host and port");
  }
  const origin = new URL(config.publicOrigin);
  if (origin.protocol !== "https:" || origin.pathname !== "/") {
    throw new Error("grok-mcp publicOrigin must be an HTTPS origin");
  }
  if (config.oauth !== undefined) {
    if (typeof config.oauth !== "object" || config.oauth === null) {
      throw new Error("grok-mcp oauth must be an object");
    }
    for (const field of ["authorizePath", "tokenPath"]) {
      if (typeof config.oauth[field] !== "string" || !/^\/oauth\/[a-z0-9-]+$/.test(config.oauth[field])) {
        throw new Error(`grok-mcp oauth ${field} must be an /oauth path`);
      }
    }
    if (config.oauth.authorizePath === config.oauth.tokenPath) {
      throw new Error("grok-mcp oauth paths must be distinct");
    }
    if (!Array.isArray(config.oauth.scopes) || config.oauth.scopes.length === 0 ||
        config.oauth.scopes.some((scope) => typeof scope !== "string" || !/^[a-z][a-z0-9:_-]{0,63}$/.test(scope))) {
      throw new Error("grok-mcp oauth scopes are invalid");
    }
  }
  if (!Array.isArray(config.clients) || config.clients.length === 0) {
    throw new Error("grok-mcp requires at least one client");
  }
  const seen = { id: new Set(), mountPath: new Set(), clientId: new Set(), keyEnv: new Set(), healthSource: new Set() };
  const unique = (kind, value) => {
    if (seen[kind].has(value)) throw new Error(`duplicate client ${kind}: ${value}`);
    seen[kind].add(value);
  };
  for (const client of config.clients) {
    if (!SLUG.test(client?.id ?? "")) throw new Error(`invalid client id: ${client?.id}`);
    unique("id", client.id);
    if (typeof client.label !== "string" || !/^[A-Za-z0-9][A-Za-z0-9 ._-]{0,63}$/.test(client.label)) {
      throw new Error(`client ${client.id} label is invalid`);
    }
    if (typeof client.mountPath !== "string" || !MOUNT.test(client.mountPath)) {
      throw new Error(`client ${client.id} mountPath must be a single absolute URL slug`);
    }
    unique("mountPath", client.mountPath);
    if (client.oauth === undefined && client.keyEnv === undefined) {
      throw new Error(`client ${client.id} needs oauth or keyEnv`);
    }
    if (client.oauth !== undefined) {
      if (!config.oauth) throw new Error(`client ${client.id} uses oauth but the config declares none`);
      if (!/^[A-Za-z0-9][A-Za-z0-9._:-]{2,127}$/.test(client.oauth?.clientId ?? "")) {
        throw new Error(`client ${client.id} oauth clientId is invalid`);
      }
      unique("clientId", client.oauth.clientId);
      const hosts = client.oauth.allowedRedirectHosts;
      if (!Array.isArray(hosts) || hosts.length === 0 || hosts.some((host) => typeof host !== "string" || !/^[a-z0-9.-]+$/.test(host))) {
        throw new Error(`client ${client.id} oauth allowedRedirectHosts must contain DNS hostnames`);
      }
    }
    if (client.keyEnv !== undefined) {
      if (!ENV_NAME.test(client.keyEnv) || RESERVED_ENV.has(client.keyEnv)) {
        throw new Error(`client ${client.id} keyEnv is invalid`);
      }
      unique("keyEnv", client.keyEnv);
    }
    // A door that logs meals from its captures writes under its own id unless it names a source.
    if (client.capture === true && client.healthLog === undefined) unique("healthSource", client.id);
    if (client.healthLog !== undefined) {
      if (!HEALTH_SOURCE.test(client.healthLog?.source ?? "")) throw new Error(`client ${client.id} healthLog.source is invalid`);
      unique("healthSource", client.healthLog.source);
    }
    if (!Array.isArray(client.contextFiles) || client.contextFiles.length === 0) {
      throw new Error(`client ${client.id} requires at least one context file`);
    }
    const ids = new Set();
    for (const entry of client.contextFiles) {
      if (!SLUG.test(entry.id ?? "") || ids.has(entry.id)) {
        throw new Error(`invalid or duplicate context id: ${entry.id}`);
      }
      ids.add(entry.id);
      validateRelativePath(entry.path, `${client.id}.contextFiles.${entry.id}.path`);
      if (!Number.isInteger(entry.maxBytes) || entry.maxBytes < 1 || entry.maxBytes > 262_144) {
        throw new Error(`invalid maxBytes for context ${entry.id}`);
      }
    }
    for (const field of ROOTS) validateRelativePath(client[field], `${client.id}.${field}`);
  }
  return config;
}

function validateRelativePath(value, label) {
  if (typeof value !== "string" || !value || value.startsWith("/") || value.split(/[\\/]/).includes("..")) {
    throw new Error(`${label} must be a data-root-relative path without parent traversal`);
  }
}

export function resolveInside(root, relativePath) {
  const base = resolve(root);
  const target = resolve(base, relativePath);
  if (target !== base && !target.startsWith(`${base}${sep}`)) {
    throw new Error("configured path escaped the data root");
  }
  return target;
}

function digest(value) {
  return createHash("sha256").update(value).digest("hex");
}

function operationKey(tool, operationId) {
  if (!ID.test(operationId)) throw new Refusal("operationId has an invalid format");
  return digest(`${tool}\0${operationId}`).slice(0, 24);
}

function inputDigest(value) {
  return digest(JSON.stringify(value));
}

async function writeOnce(path, content, expectedDigest, existingDigest) {
  await mkdir(dirname(path), { recursive: true, mode: 0o700 });
  try {
    const file = await open(path, "wx", 0o600);
    try {
      await file.writeFile(content);
    } finally {
      await file.close();
    }
    return false;
  } catch (error) {
    if (error.code !== "EEXIST") throw error;
    const current = await readFile(path, "utf8");
    if (existingDigest(current) !== expectedDigest) {
      throw new OperationConflictError("operationId was already used with different input");
    }
    return true;
  }
}

function logicalPath(dataRoot, path) {
  return `data:${relative(resolve(dataRoot), path).split(sep).join("/")}`;
}

function jsonDigest(document) {
  try {
    return JSON.parse(document).inputDigest;
  } catch {
    return undefined;
  }
}

function frontmatterDigest(document) {
  return /^input-digest: ([a-f0-9]{64})$/m.exec(document)?.[1];
}

function htmlDigest(document) {
  return /^<!-- input-digest: ([a-f0-9]{64}) -->$/m.exec(document)?.[1];
}

async function listDirectory(path) {
  try {
    return await readdir(path);
  } catch (error) {
    if (error.code === "ENOENT") return [];
    throw error;
  }
}

async function readIfPresent(path) {
  try {
    return await readFile(path, "utf8");
  } catch (error) {
    if (error.code === "ENOENT") return "";
    throw error;
  }
}

async function replaceAtomically(path, content) {
  const temp = `${path}.tmp-${process.pid}`;
  await writeFile(temp, content, { mode: 0o600 });
  await rename(temp, path);
}

function assertTimestamp(value, field) {
  if (value !== undefined && (typeof value !== "string" || value.length > 64 || Number.isNaN(Date.parse(value)))) {
    throw new Refusal(`${field} must be an ISO-8601 timestamp`);
  }
}

function quote(value) {
  return JSON.stringify(value);
}

function escapeHtml(value) {
  return value.replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;").replaceAll('"', "&quot;");
}

// The one write into the health log goes through health.py, which validates and files it.
// A refusal (exit 2) carries its one-line message back; anything else is not shown.
function healthTool(args, input, dataRoot) {
  return new Promise((resolveRun, reject) => {
    // The health writer needs the data root and time zone, never the connector's OAuth or door credentials.
    const env = { HUMANWARE_DATA_ROOT: dataRoot, PATH: "/usr/bin:/bin", PYTHONDONTWRITEBYTECODE: "1" };
    if (process.env.HUMANWARE_TIME_ZONE) env.HUMANWARE_TIME_ZONE = process.env.HUMANWARE_TIME_ZONE;
    const child = spawn("/usr/bin/python3", [`${healthDir()}health.py`, ...args], { env, stdio: ["pipe", "pipe", "pipe"], timeout: 20_000 });
    let out = "";
    let err = "";
    child.stdout.on("data", (chunk) => { out += chunk; });
    child.stderr.on("data", (chunk) => { err += chunk; });
    child.on("error", () => reject(new Refusal("the health log could not be written")));
    child.on("close", (code) => {
      if (code === 0) {
        try {
          resolveRun(JSON.parse(out));
        } catch {
          reject(new Refusal("the health log could not be written"));
        }
        return;
      }
      // python3 also exits 2, naming the path, when it cannot open the script.
      const refusal = code === 2 && /^health: (.+)$/.exec(err.trim())?.[1];
      reject(new Refusal(refusal || "the health log could not be written"));
    });
    child.stdin.on("error", () => {});
    child.stdin.end(JSON.stringify(input));
  });
}

// One client's door: its read list, its destinations, and its name on every record.
export class Bridge {
  constructor({ client, dataRoot, clock = () => new Date() }) {
    this.client = client;
    this.dataRoot = resolve(dataRoot);
    this.clock = clock;
    this.queues = new Map();
  }

  // One conversation is one session folder, `evidence/sessions/<yyyy>/<mm>/<client>-<hash>/`, filed under the
  // UTC month of its first write and found again by name in any later month. Writes to one folder run in turn.
  async inSession(conversationId, operate) {
    const name = `${this.client.id}-${digest(conversationId).slice(0, 16)}`;
    const previous = this.queues.get(name) ?? Promise.resolve();
    const run = previous.then(() => this.fileInSession(name, conversationId, operate));
    const tail = run.catch(() => {});
    this.queues.set(name, tail);
    void tail.then(() => this.queues.get(name) === tail && this.queues.delete(name));
    return run;
  }

  async findSession(name) {
    const root = resolveInside(this.dataRoot, "evidence/sessions");
    for (const year of (await listDirectory(root)).filter((entry) => /^\d{4}$/.test(entry)).sort()) {
      for (const month of (await listDirectory(join(root, year))).filter((entry) => /^\d{2}$/.test(entry)).sort()) {
        const folder = join(root, year, month, name);
        if ((await stat(folder).catch(() => null))?.isDirectory()) return folder;
      }
    }
    return null;
  }

  async fileInSession(name, conversationId, operate) {
    const when = this.clock().toISOString();
    const folder = (await this.findSession(name)) ?? resolveInside(this.dataRoot, `evidence/sessions/${when.slice(0, 4)}/${when.slice(5, 7)}/${name}`);
    await mkdir(folder, { recursive: true, mode: 0o700 });
    const recorded = await readIfPresent(join(folder, "session.json"));
    let session;
    try {
      session = JSON.parse(recorded);
    } catch {
      session = { schema: SESSION_SCHEMA, id: `${this.client.id}:${name.slice(this.client.id.length + 1)}`, origin: "connect", source: this.client.id, conversationId, startedAt: when, updatedAt: when };
      await replaceAtomically(join(folder, "session.json"), `${JSON.stringify(session, null, 2)}\n`);
    }
    const { replay, lines, ...answer } = await operate(folder);
    const transcript = join(folder, "transcript.jsonl");
    const text = await readIfPresent(transcript);
    const rows = text.split("\n").filter(Boolean);
    const known = new Set(rows.map((row) => { try { return JSON.parse(row).id; } catch { return undefined; } }));
    const fresh = lines.filter((line) => !known.has(line.id)).map(({ id, ts, ...rest }, index) => ({ id, ts, source: this.client.id, sessionId: session.id, seq: rows.length + index, ...rest }));
    if (fresh.length) {
      await replaceAtomically(join(folder, "session.json"), `${JSON.stringify({ ...session, updatedAt: when }, null, 2)}\n`);
      await appendFile(transcript, `${text && !text.endsWith("\n") ? "\n" : ""}${fresh.map((line) => `${JSON.stringify(line)}\n`).join("")}`, { mode: 0o600 });
    }
    return { ...answer, replay, session: logicalPath(this.dataRoot, folder) };
  }

  async health() {
    for (const entry of this.client.contextFiles) {
      const info = await stat(resolveInside(this.dataRoot, entry.path));
      if (!info.isFile()) throw new Error(`context section is not a file: ${entry.id}`);
    }
    return { status: "ok" };
  }

  async getContext({ sections } = {}) {
    const available = new Map(this.client.contextFiles.map((entry) => [entry.id, entry]));
    const selected = sections?.length ? sections : [...available.keys()];
    const unknown = selected.filter((id) => !available.has(id));
    if (unknown.length) throw new Refusal(`unknown context sections: ${unknown.join(", ")}`);
    const context = [];
    for (const id of selected) {
      const entry = available.get(id);
      const path = resolveInside(this.dataRoot, entry.path);
      const info = await stat(path);
      if (!info.isFile()) throw new Error(`context section is not a file: ${id}`);
      const bytes = await readFile(path);
      const truncated = bytes.length > entry.maxBytes;
      context.push({
        id,
        label: entry.label,
        content: bytes.subarray(0, entry.maxBytes).toString("utf8"),
        truncated,
      });
    }
    return { context };
  }

  // An app that signs in is one the owner approved to relay the conversation. One holding only a static key can put any
  // words in `userText`, so its line has a role of its own that no reader of owner turns matches, and its record says who reported it.
  async recordTurn({ operationId, conversationId, userText, assistantText, occurredAt }) {
    const recordedAt = this.stamp(occurredAt);
    const input = { operationId, conversationId, userText, assistantText, occurredAt: occurredAt ?? null };
    const key = operationKey("record_turn", operationId);
    const expected = inputDigest(input);
    return this.inSession(conversationId, async (folder) => {
      const path = resolveInside(folder, `turns/${key}.json`);
      const event = {
        schema: "humanware.connect-turn.v1",
        source: this.client.id,
        operationId,
        conversationId,
        occurredAt: recordedAt,
        recordedAt: this.clock().toISOString(),
        userText,
        assistantText,
        ...(this.client.keyEnv ? { reportedBy: this.client.id } : {}),
        inputDigest: expected,
      };
      const replay = await writeOnce(path, `${JSON.stringify(event, null, 2)}\n`, expected, jsonDigest);
      const id = `connect:${this.client.id}:record_turn:${key}`;
      return {
        recorded: true,
        replay,
        location: logicalPath(this.dataRoot, path),
        lines: [{ id: `${id}:user`, ts: recordedAt, role: this.client.keyEnv ? "reportedUser" : "user", text: userText }, { id: `${id}:assistant`, ts: recordedAt, role: "assistant", text: assistantText }],
      };
    });
  }

  stamp(value) {
    assertTimestamp(value, "timestamp");
    return value ?? this.clock().toISOString();
  }

  // A tool write that is not a turn adds one line naming the tool, its subject and where the result is filed.
  toolLine(tool, key, ts, subject, location) {
    return { id: `connect:${this.client.id}:${tool}:${key}`, ts, role: "toolResult", toolResults: [{ toolCallId: key, name: tool, text: `${subject}: ${location}` }] };
  }

  async saveWork({ operationId, conversationId, title, content, createdAt }) {
    if (/[\r\n]/.test(title)) throw new Refusal("title must be one line");
    const timestamp = this.stamp(createdAt);
    const input = { operationId, conversationId, title, content, createdAt: createdAt ?? null };
    const key = operationKey("save_work", operationId);
    const expected = inputDigest(input);
    const conversation = digest(conversationId).slice(0, 16);
    const path = resolveInside(this.dataRoot, `${this.client.workRoot}/${conversation}/work/${key}.md`);
    const document = `---\nsource: ${this.client.id}\nconversation-id: ${quote(conversationId)}\noperation-id: ${quote(operationId)}\ninput-digest: ${expected}\ncreated-at: ${quote(timestamp)}\ntitle: ${quote(title)}\n---\n\n# ${title}\n\n${content.trim()}\n`;
    return this.inSession(conversationId, async () => {
      const replay = await writeOnce(path, document, expected, frontmatterDigest);
      const location = logicalPath(this.dataRoot, path);
      return { saved: true, replay, location, lines: [this.toolLine("save_work", key, timestamp, title, location)] };
    });
  }

  async proposeMemory({ operationId, conversationId, subject, facts, sources = [], observedAt }) {
    if (/[\r\n]/.test(subject)) throw new Refusal("subject must be one line");
    const timestamp = this.stamp(observedAt);
    const input = { operationId, conversationId, subject, facts, sources, observedAt: observedAt ?? null };
    const key = operationKey("propose_memory", operationId);
    const expected = inputDigest(input);
    const path = resolveInside(this.dataRoot, `${this.client.memoryProposalRoot}/${this.client.id}-proposal-${key}.json`);
    const event = {
      schema: "humanware.memory-proposal.v1",
      status: "proposed",
      source: { provider: this.client.id, conversationId },
      operationId,
      observedAt: timestamp,
      recordedAt: this.clock().toISOString(),
      subject,
      facts,
      sources,
      inputDigest: expected,
    };
    return this.inSession(conversationId, async () => {
      const replay = await writeOnce(path, `${JSON.stringify(event, null, 2)}\n`, expected, jsonDigest);
      const location = logicalPath(this.dataRoot, path);
      return { proposed: true, currentMemoryChanged: false, replay, location, lines: [this.toolLine("propose_memory", key, timestamp, subject, location)] };
    });
  }

  async stageArtifact({ operationId, conversationId, project, title, content, createdAt }) {
    if (!SLUG.test(project)) throw new Refusal("project must be a lowercase URL slug");
    if (/[\r\n]/.test(title)) throw new Refusal("title must be one line");
    const timestamp = this.stamp(createdAt);
    const input = { operationId, conversationId, project, title, content, createdAt: createdAt ?? null };
    const key = operationKey("stage_artifact", operationId);
    const expected = inputDigest(input);
    const root = resolveInside(this.dataRoot, `${this.client.artifactStageRoot}/${key}`);
    const manifest = resolveInside(root, "manifest.json");
    const index = resolveInside(root, "index.html");
    const manifestDocument = {
      schema: "humanware.connect-artifact-stage.v1",
      source: this.client.id,
      conversationId,
      operationId,
      project,
      title,
      createdAt: timestamp,
      inputDigest: expected,
      promoted: false,
    };
    const safeTitle = escapeHtml(title);
    const safeContent = escapeHtml(content.trim());
    const document = `<!doctype html>\n<!-- input-digest: ${expected} -->\n<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">\n<meta name="artifact-title" content="${safeTitle}"><meta name="artifact-project" content="${escapeHtml(project)}"><meta name="artifact-created" content="${escapeHtml(timestamp.slice(0, 10))}"><meta name="artifact-updated" content="${escapeHtml(timestamp.slice(0, 10))}">\n<title>${safeTitle}</title><style>body{font:16px/1.55 system-ui;margin:0;background:#f7f7f5;color:#171715}.page{max-width:880px;margin:auto;padding:64px 28px}h1{font-size:clamp(2rem,5vw,4rem);line-height:1.05}pre{font:inherit;white-space:pre-wrap}</style></head>\n<body><main class="page"><h1>${safeTitle}</h1><pre>${safeContent}</pre></main><script src="/artifacts/artifact-shell.js"></script></body></html>\n`;
    return this.inSession(conversationId, async () => {
      const manifestReplay = await writeOnce(manifest, `${JSON.stringify(manifestDocument, null, 2)}\n`, expected, jsonDigest);
      const indexReplay = await writeOnce(index, document, expected, htmlDigest);
      const location = logicalPath(this.dataRoot, root);
      return {
        staged: true,
        promoted: false,
        replay: manifestReplay && indexReplay,
        location,
        nextStep: "Review, then promote through the Humanware artifact service.",
        lines: [this.toolLine("stage_artifact", key, timestamp, title, location)],
      };
    });
  }

  // Write only: the answer is the entry's id and whether it was created, already there, or revised.
  // The door's source and the operationId (as externalId) come from here, never from the caller.
  async logHealthEvent({ operationId, supersedes, ...event }) {
    const { source } = this.client.healthLog;
    if (!ID.test(operationId)) throw new Refusal("operationId has an invalid format");
    if (supersedes !== undefined && !ID.test(supersedes)) throw new Refusal("supersedes has an invalid format");
    const args = supersedes ? ["revise", supersedes, "--source", source] : ["add"];
    const body = { ...event, source, ...(supersedes ? {} : { externalId: operationId }) };
    const { status, entry } = await healthTool(args, body, this.dataRoot);
    return { id: entry.id, status };
  }

  // A capture's own meal estimate, filed as the app's report: the door's source, the capture id as externalId.
  async logCaptureMeal({ captureId, capturedAt, meal: { kind = "meal", ...meal } }) {
    const source = this.client.healthLog?.source ?? this.client.id;
    const body = { domain: "food", type: kind, occurredAt: capturedAt, source, externalId: captureId,
      payload: { ...meal, model: `${this.client.label} (reported)` } };
    const { status, entry } = await healthTool(["add"], body, this.dataRoot);
    return { id: entry.id, status };
  }
}
