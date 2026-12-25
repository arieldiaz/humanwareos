#!/usr/bin/env node

import {cpSync, existsSync, lstatSync, mkdirSync, readFileSync, readdirSync, realpathSync, renameSync, rmSync, writeFileSync} from "node:fs";
import {createHash} from "node:crypto";
import {fileURLToPath} from "node:url";
import {basename, dirname, join} from "node:path";
import {readAgentEntries} from "./openclaw-agent-entries.mjs";

const CONTEXT_FILES = ["AGENTS.md", "SOUL.md", "IDENTITY.md", "USER.md", "MEMORY.md"];

function fail(message) {
  throw new Error(`openclaw-workspaces: ${message}`);
}

function safeAgentId(value) {
  const id = String(value ?? "").trim();
  if (!/^[a-z][a-z0-9-]*$/.test(id)) fail(`unsafe agent id ${id || "<empty>"}`);
  return id;
}

function pathExists(path) {
  try {
    lstatSync(path);
    return true;
  } catch (error) {
    if (error.code === "ENOENT") return false;
    throw error;
  }
}

function contentHash(content) {
  return createHash("sha256").update(content).digest("hex");
}

function treeHash(path) {
  const hash = createHash("sha256");
  const visit = (directory, relative = "") => {
    for (const name of readdirSync(directory).sort()) {
      const absolute = join(directory, name);
      const child = relative ? join(relative, name) : name;
      const stat = lstatSync(absolute);
      if (stat.isDirectory()) {
        hash.update(`d:${child}\n`);
        visit(absolute, child);
      } else if (stat.isFile()) {
        hash.update(`f:${child}\n`);
        hash.update(readFileSync(absolute));
      } else {
        fail(`unsupported skill projection entry ${absolute}`);
      }
    }
  };
  visit(path);
  return hash.digest("hex");
}

function projectionMatches(path, expectedHash) {
  if (!pathExists(path)) return false;
  const stat = lstatSync(path);
  if (!stat.isFile() || stat.isSymbolicLink()) return false;
  return contentHash(readFileSync(path)) === expectedHash;
}

function removeExpectedProjection(path, expectedHash) {
  if (!pathExists(path)) return;
  if (!projectionMatches(path, expectedHash)) fail(`refusing to remove modified projection ${path}`);
  rmSync(path);
}

function removeExpectedTree(path, expectedHash) {
  if (!pathExists(path)) return;
  const stat = lstatSync(path);
  if (!stat.isDirectory() || stat.isSymbolicLink() || treeHash(path) !== expectedHash) fail(`refusing to remove modified projection ${path}`);
  rmSync(path, {recursive: true});
}

function rollback(actions) {
  for (const action of [...actions].reverse()) {
    if (action.kind === "directory") {
      try {
        rmSync(action.path, {recursive: false});
      } catch (error) {
        if (error.code !== "ENOENT" && error.code !== "ENOTEMPTY") throw error;
      }
      continue;
    }
    if (action.kind === "tree") {
      if (action.expectedHash) removeExpectedTree(action.path, action.expectedHash);
      if (action.backup && pathExists(action.backup)) renameSync(action.backup, action.path);
      continue;
    }
    if (action.expectedHash) removeExpectedProjection(action.path, action.expectedHash);
    if (action.backup && pathExists(action.backup)) renameSync(action.backup, action.path);
  }
}

// `suffix` carries data-plane content that must never enter the runtime bundle.
function installProjection(path, source, backup, actions, suffix = "") {
  const content = Buffer.concat([readFileSync(source), Buffer.from(suffix)]);
  const expectedHash = contentHash(content);
  if (projectionMatches(path, expectedHash)) {
    actions.push({kind: "projection", path, source, expectedHash, unchanged: true});
    return;
  }
  let saved;
  if (pathExists(path)) {
    mkdirSync(dirname(backup), {recursive: true});
    renameSync(path, backup);
    saved = backup;
  }
  const temporary = join(dirname(path), `.${basename(path)}.humanware-${process.pid}`);
  writeFileSync(temporary, content, {mode: 0o600});
  renameSync(temporary, path);
  actions.push({kind: "projection", path, source, expectedHash, backup: saved});
}

function installTree(path, source, backup, actions) {
  const expectedHash = treeHash(source);
  const matches = pathExists(path) && lstatSync(path).isDirectory() && !lstatSync(path).isSymbolicLink() && treeHash(path) === expectedHash;
  if (matches) {
    actions.push({kind: "tree", path, source, expectedHash, unchanged: true});
    return;
  }
  let saved;
  if (pathExists(path)) {
    mkdirSync(dirname(backup), {recursive: true});
    renameSync(path, backup);
    saved = backup;
  }
  cpSync(source, path, {recursive: true});
  actions.push({kind: "tree", path, source, expectedHash, backup: saved});
}

export function applyWorkspaceContext({runtimeDir, configPath, backupDir}) {
  if (existsSync(join(backupDir, "manifest.json"))) fail(`backup manifest already exists at ${backupDir}`);
  const config = JSON.parse(readFileSync(configPath, "utf8"));
  const instance = JSON.parse(readFileSync(join(runtimeDir, "config", "instance.json"), "utf8"));
  const agents = readAgentEntries(config).entries.map(([id, agent]) => ({...agent, id}));
  const actions = [];
  const portraitPath = join(instance.paths.dataRoot, "current", "memory", "portrait.md");
  const portrait = existsSync(portraitPath) ? `\n## The human\n\n${readFileSync(portraitPath, "utf8").trim()}\n` : "";

  for (const agent of agents) {
    const id = safeAgentId(agent.id);
    const workspace = String(agent.workspace ?? "");
    if (!workspace.startsWith("/")) fail(`workspace for ${id} must be absolute`);
    for (const filename of CONTEXT_FILES) {
      const target = join(runtimeDir, "instructions", "openclaw", id, filename);
      if (!existsSync(target)) fail(`missing rendered context ${target}`);
    }
    if (!existsSync(join(runtimeDir, "instructions", "skills"))) fail("canonical runtime skills are missing");
    if (!existsSync(join(instance.paths.dataRoot, "current", "memory", "index.md"))) fail("current memory index is missing");
  }

  try {
    for (const agent of agents) {
      const id = safeAgentId(agent.id);
      const workspace = String(agent.workspace);
      if (!pathExists(workspace)) {
        mkdirSync(workspace, {recursive: true});
        actions.push({kind: "directory", path: workspace});
      }
      for (const filename of CONTEXT_FILES) {
        installProjection(join(workspace, filename), join(runtimeDir, "instructions", "openclaw", id, filename), join(backupDir, "saved", id, filename), actions, filename === "USER.md" ? portrait : "");
      }
      installTree(join(workspace, "skills"), join(runtimeDir, "instructions", "skills"), join(backupDir, "saved", id, "skills"), actions);
      const bootstrap = join(workspace, "BOOTSTRAP.md");
      if (pathExists(bootstrap)) {
        const backup = join(backupDir, "saved", id, "BOOTSTRAP.md");
        mkdirSync(dirname(backup), {recursive: true});
        renameSync(bootstrap, backup);
        actions.push({kind: "file", path: bootstrap, backup});
      }
    }
    mkdirSync(backupDir, {recursive: true});
    writeFileSync(join(backupDir, "manifest.json"), `${JSON.stringify({schemaVersion: 1, runtimeDir, actions}, null, 2)}\n`, {mode: 0o600});
  } catch (error) {
    rollback(actions);
    throw error;
  }
  return actions;
}

export function restoreWorkspaceContext(backupDir) {
  const manifestPath = join(backupDir, "manifest.json");
  if (!existsSync(manifestPath)) return false;
  const manifest = JSON.parse(readFileSync(manifestPath, "utf8"));
  rollback(manifest.actions.filter((action) => !action.unchanged));
  return true;
}

if (process.argv[1] && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  const [mode, first, second] = process.argv.slice(2);
  try {
    if (mode === "apply" && first && second) applyWorkspaceContext({runtimeDir: first, configPath: second, backupDir: process.env.HUMANWARE_WORKSPACE_BACKUP_DIR || fail("HUMANWARE_WORKSPACE_BACKUP_DIR is required")});
    else if (mode === "restore" && first) restoreWorkspaceContext(first);
    else fail("usage: materialize-openclaw-workspaces.mjs apply RUNTIME_DIR CONFIG_PATH | restore BACKUP_DIR");
  } catch (error) {
    console.error(error.message);
    process.exit(1);
  }
}
