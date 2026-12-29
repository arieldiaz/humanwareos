#!/usr/bin/env node
// Role names are stable. Only the instance profile policy chooses models.
import {readFileSync, writeFileSync} from "node:fs";
import {fileURLToPath} from "node:url";
import {alternatives, loadProfilePolicy} from "./render-openclaw-runtime-profiles.mjs";

function bindings(policy) {
  const rows = [];
  const add = (name, owner, primary, rest) => {
    if (owner[primary]) rows.push({name, owner, primary, rest});
  };
  add("default", policy, "defaultProfile", "fallbackProfiles");
  for (const [agent, entry] of Object.entries(policy.agents)) {
    add(agent + ".root", entry, "defaultProfile", "fallbackProfiles");
    add(agent + ".worker", entry, "workerProfile", "workerFallbackProfiles");
    add(agent + ".small", entry, "smallProfile", "smallFallbackProfiles");
  }
  return rows;
}

export function roles(policy) {
  return bindings(policy).map(({name, owner, primary, rest}) => {
    const first = policy.profiles[owner[primary]];
    if (!first || first.enabled === false || !first.model?.includes("/")) throw Error("Invalid primary: " + name);
    alternatives(policy.profiles, first, owner[rest], name);
    const choices = [owner[primary], ...(owner[rest] ?? [])].map(id => {
      const p = policy.profiles[id];
      return {id, model:p.model, thinking:p.reasoning, fast:p.fastMode};
    });
    return {name, choices, fixed:Boolean(first.authProfile || first.runtime === "acp")};
  });
}

// Reorder approved profiles in an instance worktree, never the active config.
export function promote(policy, name, expected, id) {
  const row = roles(policy).find(r => r.name === name);
  if (!row || row.fixed || row.choices[0].id !== expected || !row.choices.some(c => c.id === id))
    throw Error("Unapproved or stale selection");
  const {owner, primary, rest} = bindings(policy).find(b => b.name === name);
  owner[primary] = id;
  owner[rest] = row.choices.map(c => c.id).filter(other => other !== id);
  return owner;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const [mode, path, name, expected, id] = process.argv.slice(2);
  const policy = loadProfilePolicy(path);
  if (mode === "list") console.log(JSON.stringify(roles(policy)));
  else if (mode === "promote") {
    const raw = JSON.parse(readFileSync(path, "utf8"));
    const {owner, primary, rest} = bindings(raw).find(b => b.name === name) ?? {};
    const updated = promote(policy, name, expected, id);
    owner[primary] = updated[primary];
    owner[rest] = updated[rest];
    writeFileSync(path, JSON.stringify(raw, null, 2) + "\n");
  } else throw Error("Usage: model-roles.mjs list POLICY | promote POLICY ROLE EXPECTED PROFILE");
}
