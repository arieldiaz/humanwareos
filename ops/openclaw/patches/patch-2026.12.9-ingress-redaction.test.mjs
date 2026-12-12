import assert from "node:assert/strict";
import {execFileSync} from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import {fileURLToPath} from "node:url";
import {stockCopy} from "./stock-openclaw.mjs";

const patchPath = fileURLToPath(new URL("./patch-2026.12.9-ingress-redaction.mjs", import.meta.url));
const bundles = {core: [/^ingress-queue-.*\.mjs$/, /^dead-letters-.*\.mjs$/]};
const apply = (env) => execFileSync(process.execPath, [patchPath], {env, stdio: "pipe"});
const bundle = (dir, prefix) => {
  const [file] = fs.readdirSync(dir).filter((name) => new RegExp(`^${prefix}-[A-Za-z0-9_-]+\\.mjs$`).test(name) && fs.readFileSync(path.join(dir, name), "utf8").includes(`//!src/`));
  return fs.readFileSync(path.join(dir, file), "utf8");
};
const between = (source, start, end) => source.slice(source.indexOf(start), source.indexOf(end, source.indexOf(start)));

test("the stock queue persists a redacted payload", (t) => {
  const {env, core} = stockCopy(t, bundles);
  apply(env);
  const source = bundle(core, "ingress-queue");
  const helper = between(source, "function redactIngressSecrets", "\n");
  const serialize = between(source, "const serializeEvent=", ";const enqueueBatch");
  const serializeEvent = Function("idFrom", "l", `${helper}\n${serialize};return serializeEvent;`)((id) => id, () => 1);
  const stored = JSON.parse(serializeEvent({id: "e1", payload: {kind: "events-api", body: {token: "secret", event: {text: "hello", nested: [{Authorization: "x"}]}}}}).payloadJson);
  assert.equal(stored.body.token, "[REDACTED]");
  assert.equal(stored.body.event.text, "hello");
  assert.equal(stored.body.event.nested[0].Authorization, "[REDACTED]");
});

test("the stock dead-letter list and resubmit JSON output redact secrets", async (t) => {
  const {env, core} = stockCopy(t, bundles);
  apply(env);
  const body = bundle(core, "dead-letters").replace(/^import[^\n]*\n/gm, "").replace(/export\{[^}]*\};?\s*$/, "");
  const written = [];
  let queue;
  const deps = {
    defaultRuntime: {writeJson: (value) => written.push(value), log: () => {}},
    terminalText: (strings, ...values) => String.raw(strings, ...values),
    theme: new Proxy({}, {get: () => (text) => text}),
    createChannelIngressQueue: () => queue,
    formatDurationHuman: String,
    throwExpectedCliError: (message) => { throw new Error(message); },
    parseLogsPositiveInt: (value, fallback) => value ?? fallback,
  };
  const commands = Function(...Object.keys(deps), `${body};return {list: channelsDeadLettersListCommand, resubmit: channelsDeadLettersResubmitCommand};`)(...Object.values(deps));
  queue = {listFailed: async () => [{id: "e1", payload: {body: {token: "secret", text: "hello"}}}], resubmit: async () => ({kind: "resubmitted", record: {payload: {body: {token: "a"}}}})};
  await commands.list({channel: "slack", json: true});
  assert.equal(written[0].deadLetters[0].payload.body.token, "[REDACTED]");
  assert.equal(written[0].deadLetters[0].payload.body.text, "hello");
  await commands.resubmit("e1", {channel: "slack", json: true});
  assert.equal(written[1].result.record.payload.body.token, "[REDACTED]");
});

test("is idempotent, parses, and fails closed on another version", (t) => {
  const {env, core} = stockCopy(t, bundles);
  apply(env);
  const snap = () => fs.readdirSync(core).map((name) => fs.readFileSync(path.join(core, name), "utf8"));
  const patched = snap();
  for (const name of fs.readdirSync(core)) execFileSync(process.execPath, ["--check", path.join(core, name)]);
  apply(env);
  assert.deepEqual(snap(), patched);
  const other = stockCopy(t, bundles);
  fs.writeFileSync(path.join(other.env.OPENCLAW_PACKAGE_ROOT, "package.json"), JSON.stringify({version: "2026.12.10"}));
  assert.throws(() => apply(other.env));
});
