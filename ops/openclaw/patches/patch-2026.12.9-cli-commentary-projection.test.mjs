import assert from "node:assert/strict";
import {execFileSync} from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import {fileURLToPath} from "node:url";
import {stockCopy} from "./stock-openclaw.mjs";

const patchPath = fileURLToPath(new URL("./patch-2026.12.9-cli-commentary-projection.mjs", import.meta.url));
const parserFiles = [/^cli-live-session-registry-.*\.mjs$/];
const apply = (env) => execFileSync(process.execPath, [patchPath], {env, stdio: "pipe"});

test("classifies pre-tool CLI text as commentary without a listener in the stock parser", (t) => {
  const {env, core} = stockCopy(t, {core: parserFiles});
  const read = () => Object.fromEntries(fs.readdirSync(core).map((name) => [name, fs.readFileSync(path.join(core, name), "utf8")]));
  const stock = read();
  apply(env);
  const patched = read();
  const changed = Object.keys(stock).filter((name) => stock[name] !== patched[name]);
  assert.equal(changed.length, 1);
  const [file] = changed;
  assert.equal(patched[file], stock[file].replace("const F=Boolean(e.onCommentaryText)&&supportsCliJsonlToolEvents(e);", "const F=/*humanware:project-cli-pretool-commentary*/supportsCliJsonlToolEvents(e);"));
  // The flag still gates buffering, the commentary flush, and listener delivery in the same parser.
  assert.match(patched[file], /if\(F\)\{i=`\$\{i\}\$\{e\}`;return\}/);
  assert.match(patched[file], /c\.flushCommentary\(n\.length\);if\(r\)e\.onCommentaryText\?\.\(r\)/);
  execFileSync(process.execPath, ["--check", path.join(core, file)]);
  apply(env);
  assert.deepEqual(read(), patched);
});

test("refuses a different OpenClaw version and leaves the bundle untouched", (t) => {
  const {env, core} = stockCopy(t, {core: parserFiles});
  fs.writeFileSync(path.join(env.OPENCLAW_PACKAGE_ROOT, "package.json"), JSON.stringify({version: "2026.12.10"}));
  const before = fs.readdirSync(core).map((name) => fs.readFileSync(path.join(core, name), "utf8"));
  assert.throws(() => apply(env));
  assert.deepEqual(fs.readdirSync(core).map((name) => fs.readFileSync(path.join(core, name), "utf8")), before);
});
