import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import {SUPPORTED_VERSION, resolveSlackPluginDist} from "./slack-plugin-root.mjs";

function fixture(t, version) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "slack-plugin-roots-"));
  t.after(() => fs.rmSync(root, {recursive: true, force: true}));
  fs.writeFileSync(path.join(root, "package.json"), JSON.stringify({version}));
  const projects = path.join(root, "projects");
  fs.mkdirSync(projects);
  const add = (name, pluginVersion) => {
    const plugin = path.join(projects, `openclaw-slack-${name}`, "node_modules", "@openclaw", "slack");
    fs.mkdirSync(path.join(plugin, "dist"), {recursive: true});
    fs.writeFileSync(path.join(plugin, "package.json"), JSON.stringify({version: pluginVersion}));
    return plugin;
  };
  return {add, env: {OPENCLAW_PACKAGE_ROOT: root, OPENCLAW_NPM_PROJECTS_DIR: projects}};
}

test("resolves the supported Slack plugin with old and new installs present", (t) => {
  const {add, env} = fixture(t, SUPPORTED_VERSION);
  add("old-generation", "2026.9.1");
  const current = add("new-generation", SUPPORTED_VERSION);
  assert.equal(resolveSlackPluginDist(env), path.join(current, "dist"));
});

test("older OpenClaw versions are rejected", (t) => {
  const {add, env} = fixture(t, "2026.9.1");
  add("old-generation", "2026.9.1");
  assert.throws(() => resolveSlackPluginDist(env), /Unsupported OpenClaw version 2026.9.1/);
});

test("ambiguous and absent plugin versions fail without choosing a directory by age", (t) => {
  const {add, env} = fixture(t, SUPPORTED_VERSION);
  add("old", "2026.9.1");
  assert.throws(() => resolveSlackPluginDist(env), /found 0/);
  const a = add("a", SUPPORTED_VERSION);
  add("b", SUPPORTED_VERSION);
  assert.throws(() => resolveSlackPluginDist(env), /found 2/);
  assert.equal(resolveSlackPluginDist({...env, OPENCLAW_SLACK_PLUGIN_ROOT: a}), path.join(a, "dist"));
  assert.throws(() => resolveSlackPluginDist({...env, OPENCLAW_SLACK_PLUGIN_ROOT: a, OPENCLAW_SLACK_DIST: "/other/dist"}), /Conflicting/);
});

test("explicit plugin roots remain version scoped", (t) => {
  const {add, env} = fixture(t, SUPPORTED_VERSION);
  const unsupported = add("future", "2026.10.1");
  assert.throws(() => resolveSlackPluginDist({...env, OPENCLAW_SLACK_PLUGIN_ROOT: unsupported}), /Unsupported Slack plugin version/);
});
