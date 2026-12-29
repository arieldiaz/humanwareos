#!/usr/bin/env node

import {readFileSync, realpathSync, writeFileSync} from "node:fs";
import {createRequire} from "node:module";
import {fileURLToPath} from "node:url";
import {basename, dirname, join} from "node:path";
import {readAgentEntries} from "./openclaw-agent-entries.mjs";

function fail(message) {
  throw new Error(`runtime-profiles: ${message}`);
}

function requireObject(value, label) {
  if (!value || typeof value !== "object" || Array.isArray(value)) fail(`${label} must be an object`);
  return value;
}

function profileDefaults(profile) {
  return {
    ...(profile.reasoning ? {thinkingDefault: String(profile.reasoning)} : {}),
    ...(profile.fastMode !== undefined ? {fastModeDefault: profile.fastMode} : {}),
  };
}

function setHarnessModel(source, harness, model, selectedHarnessModels) {
  const prior = selectedHarnessModels.get(harness);
  if (prior && prior !== model) fail(`ACP harness ${harness} selected with conflicting models ${prior} and ${model}`);
  selectedHarnessModels.set(harness, model);
  const agent = source?.plugins?.entries?.acpx?.config?.agents?.[harness];
  if (!agent || typeof agent !== "object" || Array.isArray(agent)) fail(`ACP harness ${harness} is not configured in plugins.entries.acpx.config.agents`);
  const args = Array.isArray(agent.args) ? [...agent.args] : [];
  const modelIndex = args.indexOf("--model");
  if (modelIndex >= 0) {
    if (modelIndex + 1 >= args.length) fail(`ACP harness ${harness} has --model without a value`);
    args[modelIndex + 1] = model;
  } else {
    args.unshift("--model", model);
  }
  agent.args = args;
}

function runtimeId(profile) {
  if (profile.runtime === "native") return "openclaw";
  if (profile.runtime === "cli") return String(profile.backend ?? profile.harness ?? "").trim();
  if (profile.runtime === "app-server") return String(profile.backend ?? profile.harness ?? "").trim();
  return "";
}

export const profileCatalogPath = fileURLToPath(new URL("../runtime/profile-catalog.json", import.meta.url));

// The framework catalog owns profile definitions. The instance file keeps the
// selection (defaultProfile and per-agent policy) plus optional `profiles`
// entries that add to or override catalog entries field by field.
export function mergeProfilePolicy(catalog, instance) {
  if (catalog?.schemaVersion !== 1) fail("profile catalog must declare schemaVersion 1");
  const profiles = structuredClone(requireObject(catalog.profiles, "catalog profiles"));
  const policy = requireObject(instance, "instance profiles");
  if (policy.profiles !== undefined) {
    for (const [id, override] of Object.entries(requireObject(policy.profiles, "instance profiles.profiles"))) {
      profiles[id] = {...(profiles[id] ?? {}), ...requireObject(override, `instance profile ${id}`)};
    }
  }
  return {...policy, profiles};
}

export function loadProfilePolicy(instancePath, catalogPath = profileCatalogPath) {
  return mergeProfilePolicy(JSON.parse(readFileSync(catalogPath, "utf8")), JSON.parse(readFileSync(instancePath, "utf8")));
}

// Resolve alternatives by profile, never by a second provider/model list.
// The role keeps its own reasoning level. [] deliberately clears inherited routes.
export function alternatives(profiles, primary, ids, role) {
  if (ids === undefined) return {};
  if (!Array.isArray(ids) || !primary || primary.runtime === "acp") fail(`${role} needs an embedded primary and an array of fallback profiles`);
  const seen = new Set([primary.model]);
  const fallbacks = ids.map(id => {
    const next = typeof id === "string" && Object.hasOwn(profiles, id) && profiles[id];
    if (!next || next.enabled === false || next.runtime === "acp" || next.authProfile || primary.authProfile)
      fail(`${role} cannot use fallback profile ${id}`);
    for (const field of ["dataScope", "permissions", "workspace", "executionMode"]) {
      if (!primary[field] || primary[field] !== next[field]) fail(`${role} fallback ${id} changes ${field}`);
    }
    if (seen.has(next.model)) fail(`${role} repeats model ${next.model}`);
    seen.add(next.model);
    return next.model;
  });
  return {fallbacks};
}

export function applyRuntimeProfiles(sourceConfig, catalog) {
  const source = structuredClone(requireObject(sourceConfig, "source config"));
  const profiles = requireObject(catalog?.profiles, "profiles");
  const agentPolicies = requireObject(catalog?.agents, "agents");
  const {keyed, entries} = readAgentEntries(source);
  const selectedHarnessModels = new Map();
  const sourceDefaultModels = source?.agents?.defaults?.models && typeof source.agents.defaults.models === "object" && !Array.isArray(source.agents.defaults.models)
    ? source.agents.defaults.models
    : {};

  // A provider names one runtime for all of its models, so a new model needs no edit.
  const providerRuntimes = {};
  for (const [profileId, profile] of Object.entries(profiles)) {
    const selected = requireObject(profile, `profile ${profileId}`);
    if (selected.enabled === false) continue;
    const model = String(selected.model ?? "").trim();
    if (!model.includes("/")) fail(`profile ${profileId} must use a provider/model reference`);
    const runtime = runtimeId(selected);
    if (!runtime && selected.runtime !== "acp") fail(`profile ${profileId} has no registered runtime id`);
    if (!runtime) continue;
    const provider = model.slice(0, model.indexOf("/"));
    const prior = providerRuntimes[provider];
    if (prior && prior.runtime !== runtime) fail(`provider ${provider} maps to conflicting runtimes ${prior.runtime} (${prior.profileId}) and ${runtime} (${profileId})`);
    providerRuntimes[provider] ??= {runtime, profileId};
  }

  const renderedAgents = entries.map(([id, agent]) => {
    const policy = requireObject(agentPolicies[id], `agent policy ${id}`);
    const selectable = (profileId, role) => {
      const selected = requireObject(profiles[profileId], `profile ${profileId}`);
      if (selected.enabled === false) fail(`agent ${id} cannot ${role} disabled profile ${profileId}`);
      return selected;
    };
    const profileId = String(policy.defaultProfile ?? catalog.defaultProfile ?? "").trim();
    if (!profileId) fail(`agent ${id} has no selected profile`);
    const profile = selectable(profileId, "select");
    const escalationProfileId = String(policy.escalationProfile ?? "").trim();
    if (escalationProfileId) selectable(escalationProfileId, "escalate to");
    // The worker profile is what a spawned child runs on when the root names no
    // model; an explicit sessions_spawn model still wins.
    const workerProfileId = String(policy.workerProfile ?? "").trim();
    const worker = workerProfileId ? selectable(workerProfileId, "delegate to") : null;
    const primaryRoutes = alternatives(profiles, profile, policy.fallbackProfiles, id);
    const workerRoutes = alternatives(profiles, worker, policy.workerFallbackProfiles, `${id} worker`);
    const workerModel = workerRoutes.fallbacks ? {primary: worker.model, ...workerRoutes} : worker?.model;
    const subagents = worker
      ? {subagents: {...(agent.subagents ?? {}), model: workerModel, ...(worker.reasoning ? {thinking: String(worker.reasoning)} : {})}}
      : {};
    const defaults = profileDefaults(profile);
    if (["native", "cli", "app-server"].includes(profile.runtime)) {
      const model = String(profile.model ?? "").trim();
      if (!model.includes("/")) fail(`profile ${profileId} must use a provider/model reference`);
      const priorModel = agent.model && typeof agent.model === "object" && !Array.isArray(agent.model) ? agent.model : {};
      // An instance can bind a profile to one saved OpenClaw account. The
      // `model@profile` primary is an explicit selection, so sessions created
      // under another account move to it on their next turn.
      const authProfile = profile.authProfile === undefined ? "" : String(profile.authProfile).trim();
      if (profile.authProfile !== undefined && !/^[a-z0-9-]+:[^\s@]+$/.test(authProfile)) fail(`profile ${profileId} has an invalid authProfile`);
      return {
        ...agent,
        model: {...priorModel, ...primaryRoutes, primary: authProfile ? `${model}@${authProfile}` : model},
        ...defaults,
        ...subagents,
        runtime: {type: "embedded"},
      };
    }

    if (profile.runtime === "acp") {
      const harness = String(profile.harness ?? "").trim();
      if (!harness) fail(`ACP profile ${profileId} must name a harness`);
      const cwd = String(agent.workspace ?? "").trim();
      if (profile.workspace === "required" && !cwd) fail(`ACP profile ${profileId} requires a workspace for agent ${id}`);
      const model = String(profile.model ?? "").trim();
      if (!model) fail(`ACP profile ${profileId} must name a model`);
      setHarnessModel(source, harness, model, selectedHarnessModels);
      return {
        ...agent,
        ...defaults,
        ...subagents,
        runtime: {
          type: "acp",
          acp: {
            agent: harness,
            backend: String(profile.backend ?? "acpx"),
            mode: String(profile.mode ?? "persistent"),
            ...(cwd ? {cwd} : {}),
          },
        },
      };
    }

    fail(`profile ${profileId} has unsupported runtime ${String(profile.runtime)}`);
  });

  if (keyed) source.agents.entries = Object.fromEntries(entries.map(([id], index) => [id, renderedAgents[index]]));
  else source.agents.list = renderedAgents;

  // The instance default profile is the model for any agent without its own.
  let defaultModel = {};
  if (catalog.defaultProfile) {
    const instanceDefault = requireObject(profiles[catalog.defaultProfile], `profile ${catalog.defaultProfile}`);
    if (instanceDefault.enabled === false) fail(`default profile ${catalog.defaultProfile} is disabled`);
    if (instanceDefault.runtime !== "acp") {
      const prior = source.agents.defaults?.model && typeof source.agents.defaults.model === "object" ? source.agents.defaults.model : {};
      defaultModel = {model: {...prior, primary: String(instanceDefault.model), ...alternatives(profiles, instanceDefault, catalog.fallbackProfiles, "gateway")}};
    }
  }

  // Model selection is unrestricted: an explicit empty policy keeps OpenClaw from
  // treating the model table as a legacy restriction. Exact entries stay for aliases
  // and win over the provider rules.
  const providerRules = Object.fromEntries(Object.entries(providerRuntimes).map(([provider, {runtime}]) => [
    `${provider}/*`,
    {...(sourceDefaultModels[`${provider}/*`] ?? {}), agentRuntime: {id: runtime}},
  ]));
  source.agents.defaults = {
    ...(source.agents.defaults ?? {}),
    ...defaultModel,
    models: {...sourceDefaultModels, ...providerRules},
    modelPolicy: source.agents.defaults?.modelPolicy ?? {},
  };

  const sourceBindings = Array.isArray(source.bindings) ? source.bindings : [];
  for (const binding of sourceBindings) {
    if (binding?.type === "acp" && binding?.match?.peer?.id === "*") fail("wildcard ACP bindings are prohibited; use an explicit ACP binding");
  }
  source.bindings = sourceBindings;

  return source;
}

export function loadJson5(path) {
  const text = readFileSync(path, "utf8");
  try {
    return JSON.parse(text);
  } catch {
    const require = createRequire(import.meta.url);
    let JSON5;
    try {
      JSON5 = require("/opt/homebrew/lib/node_modules/openclaw/node_modules/json5");
    } catch {
      JSON5 = require("json5");
    }
    return JSON5.parse(text);
  }
}

export function canonicalRuntimeRoot(path) {
  try {
    return realpathSync(path);
  } catch (error) {
    if (error.code !== "ENOENT") throw error;
    return join(realpathSync(dirname(path)), basename(path));
  }
}

if (process.argv[1] && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  const [sourcePath, profilesPath, outputPath, runtimeRoot] = process.argv.slice(2);
  if (!sourcePath || !profilesPath || !outputPath) {
    console.error("Usage: render-openclaw-runtime-profiles.mjs SOURCE PROFILES OUTPUT [RUNTIME_ROOT]");
    process.exit(2);
  }
  try {
    const rendered = applyRuntimeProfiles(loadJson5(sourcePath), loadProfilePolicy(profilesPath));
    let serialized = JSON.stringify(rendered, null, 2);
    if (serialized.includes("__HUMANWARE_RUNTIME_ROOT__") && !runtimeRoot) fail("source config requires RUNTIME_ROOT");
    if (runtimeRoot) serialized = serialized.replaceAll("__HUMANWARE_RUNTIME_ROOT__", JSON.stringify(canonicalRuntimeRoot(runtimeRoot)).slice(1, -1));
    writeFileSync(outputPath, `${serialized}\n`, {mode: 0o600});
  } catch (error) {
    console.error(error.message);
    process.exit(1);
  }
}
