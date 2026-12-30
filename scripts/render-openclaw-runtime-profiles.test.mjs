import test from "node:test";
import assert from "node:assert/strict";
import {spawnSync} from "node:child_process";
import {mkdtempSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync} from "node:fs";
import {tmpdir} from "node:os";
import {join} from "node:path";
import {fileURLToPath} from "node:url";

import {applyRuntimeProfiles, loadProfilePolicy, mergeProfilePolicy, profileCatalogPath} from "./render-openclaw-runtime-profiles.mjs";

const templatePath = fileURLToPath(new URL("../templates/instance/runtime/profiles.json", import.meta.url));
const frameworkCatalog = JSON.parse(readFileSync(profileCatalogPath, "utf8"));

const source = {
  runtimePath: "__HUMANWARE_RUNTIME_ROOT__/config",
  agents: {
    defaults: {
      models: {
        "openai/gpt-5.6-sol": {alias: "sol"},
        "openai/old": {alias: "retired"},
        "local/fallback": {alias: "local"},
      },
    },
    list: [
      {id: "liv", workspace: "/data/liv", model: {primary: "openai/old", fallbacks: ["local/fallback"]}},
      {id: "max", workspace: "/data/max", model: {primary: "openai/old"}},
    ],
  },
  bindings: [
    {type: "route", agentId: "liv", match: {channel: "slack", accountId: "liv"}},
    {type: "route", agentId: "max", match: {channel: "slack", accountId: "max"}},
  ],
  plugins: {
    entries: {
      acpx: {config: {agents: {cursor: {command: "cursor-agent", args: ["--trust", "--model", "old-model", "acp"]}}}},
    },
  },
};

const catalog = {
  schemaVersion: 2,
  defaultProfile: "native",
  agents: {
    liv: {
      defaultProfile: "cursor",
      escalationProfile: "cursor-deep",
    },
    max: {defaultProfile: "native", escalationProfile: "native-deep"},
  },
  profiles: {
    native: {executionMode: "general", runtime: "native", harness: "openclaw", model: "openai/gpt-5.6-sol", reasoning: "medium", fastMode: true},
    "native-deep": {executionMode: "general", runtime: "native", harness: "openclaw", model: "openai/gpt-5.6-sol", reasoning: "high", fastMode: false},
    cursor: {executionMode: "workspace", runtime: "acp", harness: "cursor", model: "cursor/grok-medium", workspace: "required", reasoning: "medium", fastMode: true},
    "cursor-deep": {executionMode: "workspace", runtime: "acp", harness: "cursor-deep", model: "cursor/grok-high", workspace: "required", reasoning: "high", fastMode: true},
  },
};

test("renders each agent's selected profile into effective OpenClaw config", () => {
  const rendered = applyRuntimeProfiles(source, catalog);
  assert.deepEqual(rendered.agents.list[0].runtime, {
    type: "acp",
    acp: {agent: "cursor", backend: "acpx", mode: "persistent", cwd: "/data/liv"},
  });
  assert.equal(rendered.agents.list[0].thinkingDefault, "medium");
  assert.equal(rendered.agents.list[0].fastModeDefault, true);
  assert.deepEqual(rendered.agents.list[1].runtime, {type: "embedded"});
  assert.equal(rendered.agents.list[1].model.primary, "openai/gpt-5.6-sol");
  assert.equal(rendered.agents.list[1].thinkingDefault, "medium");
  assert.equal(rendered.agents.list[1].fastModeDefault, true);
  assert.equal(rendered.agents.list[0].model.primary, "openai/old");
  assert.deepEqual(rendered.plugins.entries.acpx.config.agents.cursor.args, ["--trust", "--model", "cursor/grok-medium", "acp"]);
  assert.equal(rendered.bindings[0].type, "route");
  assert.equal(rendered.agents.list[1].models, undefined);
  assert.deepEqual(rendered.agents.defaults.models, {...source.agents.defaults.models, "openai/*": {agentRuntime: {id: "openclaw"}}});
  assert.deepEqual(rendered.agents.defaults.modelPolicy, {});
});

test("leaves model selection unrestricted and keeps the instance's aliases", () => {
  const rendered = applyRuntimeProfiles(source, catalog);
  assert.equal(rendered.agents.defaults.modelPolicy.allow, undefined);
  assert.deepEqual(rendered.agents.defaults.models["openai/old"], {alias: "retired"});
  assert.deepEqual(rendered.agents.defaults.models["local/fallback"], {alias: "local"});
  assert.deepEqual(Object.keys(rendered.agents.defaults.models).filter((key) => key.endsWith("/*")), ["openai/*"]);
});

test("a provider maps to one runtime and conflicting enabled profiles fail the build", () => {
  const conflicting = structuredClone(catalog);
  conflicting.profiles.codex = {executionMode: "workspace", runtime: "app-server", harness: "codex", backend: "codex", model: "openai/gpt-6-astra"};
  assert.throws(() => applyRuntimeProfiles(source, conflicting), /provider openai maps to conflicting runtimes openclaw \(native\) and codex \(codex\)/);
  conflicting.profiles.codex.enabled = false;
  assert.deepEqual(applyRuntimeProfiles(source, conflicting).agents.defaults.models["openai/*"], {agentRuntime: {id: "openclaw"}});
});

test("keeps the reference instance's orchestrating roots and default worker", () => {
  const narrowing = JSON.parse(readFileSync(templatePath, "utf8"));
  const template = loadProfilePolicy(templatePath);
  const rendered = applyRuntimeProfiles(source, template);

  assert.equal(narrowing.profiles, undefined);
  assert.equal(template.defaultProfile, "codex-medium");
  assert.equal(template.profiles["native-low"].enabled, false);
  assert.equal(template.allowedProfiles, undefined);
  const [liv, max] = rendered.agents.list;
  assert.deepEqual(liv.runtime, {type: "embedded"});
  assert.equal(liv.model.primary, "anthropic/claude-fable-5-2");
  assert.equal(liv.thinkingDefault, "high");
  assert.deepEqual(liv.subagents, {model: "openai/gpt-5.6-sol", thinking: "medium"});
  assert.deepEqual(max.runtime, {type: "embedded"});
  assert.equal(max.model.primary, "openai/gpt-6-astra");
  assert.equal(max.thinkingDefault, "high");
  assert.deepEqual(max.subagents, {model: "openai/gpt-5.6-sol", thinking: "medium"});
  assert.deepEqual(rendered.agents.defaults.model, {primary: "openai/gpt-5.6-sol"});
  assert.equal(liv.models, undefined);
  assert.deepEqual(rendered.agents.defaults.modelPolicy, {});
  assert.equal(rendered.agents.defaults.models["anthropic/*"].agentRuntime.id, "claude-cli");
  assert.equal(rendered.agents.defaults.models["openai/*"].agentRuntime.id, "codex");
});

test("renders the worker profile over existing sub-agent settings", () => {
  const policy = structuredClone(catalog);
  policy.agents.max.workerProfile = "native-deep";
  const withSubagents = structuredClone(source);
  withSubagents.agents.list[1].subagents = {delegationMode: "prefer", model: "openai/old"};
  const rendered = applyRuntimeProfiles(withSubagents, policy);
  assert.deepEqual(rendered.agents.list[1].subagents, {delegationMode: "prefer", model: "openai/gpt-5.6-sol", thinking: "high"});
  assert.equal(rendered.agents.list[0].subagents, undefined);

  delete policy.agents.max.escalationProfile;
  policy.profiles["native-deep"].enabled = false;
  assert.throws(() => applyRuntimeProfiles(source, policy), /agent max cannot delegate to disabled profile native-deep/);
});

test("a profile's authProfile selects that account on the primary only", () => {
  const policy = structuredClone(catalog);
  policy.profiles.native.authProfile = "openai:work";
  const rendered = applyRuntimeProfiles(source, policy);
  assert.equal(rendered.agents.list[1].model.primary, "openai/gpt-5.6-sol@openai:work");
  assert.deepEqual(rendered.agents.defaults.models["openai/*"], {agentRuntime: {id: "openclaw"}});
  assert.ok(Object.keys(rendered.agents.defaults.models).every((model) => !model.includes("@")));
  assert.deepEqual(rendered.agents.defaults.model, {primary: "openai/gpt-5.6-sol"});
  policy.profiles.native.authProfile = "work";
  assert.throws(() => applyRuntimeProfiles(source, policy), /profile native has an invalid authProfile/);
});

test("renders one runtime per provider from the framework catalog", () => {
  const policy = mergeProfilePolicy(frameworkCatalog, {
    schemaVersion: 2,
    defaultProfile: "codex-low",
    agents: {
      liv: {defaultProfile: "claude-fable-high", workerProfile: "claude-sonnet-high"},
      max: {defaultProfile: "codex-astra-high", workerProfile: "codex-medium"},
    },
  });
  const rendered = applyRuntimeProfiles(source, policy);
  const rules = Object.fromEntries(Object.entries(rendered.agents.defaults.models).filter(([key]) => key.endsWith("/*")).map(([key, value]) => [key, value.agentRuntime.id]));
  assert.deepEqual(rules, {"anthropic/*": "claude-cli", "openai/*": "codex", "xai/*": "openclaw"});
  assert.deepEqual(
    ["grok-low", "grok-high"].map((id) => [frameworkCatalog.profiles[id].runtime, frameworkCatalog.profiles[id].harness, frameworkCatalog.profiles[id].model, frameworkCatalog.profiles[id].dataScope]),
    [["native", "openclaw", "xai/grok-4.7", "tier-2"], ["native", "openclaw", "xai/grok-4.7", "tier-2"]],
  );
  assert.equal(rendered.agents.list[0].model.primary, "anthropic/claude-fable-5-2");
});

test("instance profile overrides win over the framework catalog field by field", () => {
  const policy = mergeProfilePolicy(frameworkCatalog, {
    schemaVersion: 2,
    defaultProfile: "codex-low",
    agents: {
      liv: {defaultProfile: "codex-low"},
      max: {defaultProfile: "local-only"},
    },
    profiles: {
      "codex-low": {model: "openai/gpt-5.6-terra", enabled: true},
      "local-only": {executionMode: "workspace", runtime: "app-server", harness: "codex", backend: "codex", model: "openai/local", reasoning: "low", fastMode: false},
    },
  });
  assert.equal(policy.profiles["codex-low"].model, "openai/gpt-5.6-terra");
  assert.equal(policy.profiles["codex-low"].harness, "codex");
  assert.deepEqual(policy.profiles["codex-low"].aliases, frameworkCatalog.profiles["codex-low"].aliases);
  assert.equal(policy.profiles["codex-high"].model, frameworkCatalog.profiles["codex-high"].model);
  const rendered = applyRuntimeProfiles(source, policy);
  assert.equal(rendered.agents.list[0].model.primary, "openai/gpt-5.6-terra");
  assert.equal(rendered.agents.list[1].model.primary, "openai/local");
  assert.equal(rendered.agents.list[1].fastModeDefault, false);
});

test("rejects a selected profile that neither the catalog nor the instance defines", () => {
  const policy = mergeProfilePolicy(frameworkCatalog, {
    schemaVersion: 2,
    defaultProfile: "codex-low",
    agents: {
      liv: {defaultProfile: "codex-mystery"},
      max: {defaultProfile: "codex-low"},
    },
  });
  assert.throws(() => applyRuntimeProfiles(source, policy), /profile codex-mystery must be an object/);
  assert.throws(() => mergeProfilePolicy({schemaVersion: 2, profiles: {}}, {agents: {}}), /schemaVersion 1/);
});

test("renders a CLI profile's provider rule", () => {
  const cliCatalog = structuredClone(catalog);
  cliCatalog.profiles.cursor = {
    executionMode: "general",
    runtime: "cli",
    harness: "cursor",
    backend: "cursor-agent",
    model: "cursor-agent/grok-4.7-low-fast",
    reasoning: "low",
    fastMode: true,
  };
  cliCatalog.profiles["cursor-deep"] = {
    ...cliCatalog.profiles.cursor,
    model: "cursor-agent/grok-4.7-high-fast",
    reasoning: "high",
  };

  const rendered = applyRuntimeProfiles(source, cliCatalog);
  assert.deepEqual(rendered.agents.defaults.models["cursor-agent/*"], {agentRuntime: {id: "cursor-agent"}});
  assert.equal(rendered.agents.defaults.models["openai/*"].agentRuntime.id, "openclaw");
});

test("rejects a disabled selected profile", () => {
  const invalid = structuredClone(catalog);
  invalid.profiles.cursor.enabled = false;
  assert.throws(() => applyRuntimeProfiles(source, invalid), /cannot select disabled profile cursor/);
});

test("rejects wildcard ACP bindings", () => {
  const invalidSource = structuredClone(source);
  invalidSource.bindings.unshift({type: "acp", agentId: "liv", match: {channel: "slack", accountId: "liv", peer: {kind: "channel", id: "*"}}});
  assert.throws(() => applyRuntimeProfiles(invalidSource, catalog), /wildcard ACP bindings are prohibited/);
});

test("runs through an immutable-runtime symlink path", () => {
  const directory = mkdtempSync(join(tmpdir(), "runtime-profile-renderer-"));
  try {
    const script = fileURLToPath(new URL("./render-openclaw-runtime-profiles.mjs", import.meta.url));
    const linkedScript = join(directory, "renderer.mjs");
    const sourcePath = join(directory, "source.json");
    const profilesPath = join(directory, "profiles.json");
    const outputPath = join(directory, "rendered.json");
    symlinkSync(script, linkedScript);
    writeFileSync(sourcePath, JSON.stringify(source));
    writeFileSync(profilesPath, JSON.stringify({schemaVersion: 2, defaultProfile: "codex-low", agents: {liv: {defaultProfile: "claude-fable-high"}, max: {defaultProfile: "codex-low"}}}));

    const result = spawnSync(process.execPath, [linkedScript, sourcePath, profilesPath, outputPath, directory], {encoding: "utf8"});
    assert.equal(result.status, 0, result.stderr);
    const rendered = JSON.parse(readFileSync(outputPath, "utf8"));
    assert.equal(rendered.agents.list[0].runtime.type, "embedded");
    assert.equal(rendered.agents.defaults.models["anthropic/*"].agentRuntime.id, "claude-cli");
    assert.equal(rendered.runtimePath, `${realpathSync(directory)}/config`);
  } finally {
    rmSync(directory, {recursive: true, force: true});
  }
});


test("canonical keyed agents preserve the selected profiles and all agent policy", () => {
  const canonical = structuredClone(source);
  canonical.agents.entries = Object.fromEntries(canonical.agents.list.map(({id, ...entry}) => [id, {...entry, tools: {deny: ["browser"]}}]));
  delete canonical.agents.list;
  const original = structuredClone(canonical);
  const rendered = applyRuntimeProfiles(canonical, loadProfilePolicy(templatePath));
  assert.equal(rendered.agents.list, undefined);
  assert.equal(rendered.agents.entries.liv.id, undefined);
  assert.equal(rendered.agents.entries.liv.model.primary, "anthropic/claude-fable-5-2");
  assert.equal(rendered.agents.entries.max.model.primary, "openai/gpt-6-astra");
  assert.equal(rendered.agents.entries.liv.thinkingDefault, "high");
  assert.equal(rendered.agents.entries.max.fastModeDefault, true);
  assert.equal(rendered.agents.entries.max.subagents.model, "openai/gpt-5.6-sol");
  assert.deepEqual(rendered.agents.entries.liv.tools, {deny: ["browser"]});
  assert.equal(rendered.agents.entries.max.models, undefined);
  assert.deepEqual(canonical, original);
});

test("rejects ambiguous or invalid agent identities before rendering", () => {
  assert.throws(() => applyRuntimeProfiles({...source, agents: {...source.agents, entries: {max: {}}}}, catalog), /both agents.entries and agents.list/);
  assert.throws(() => applyRuntimeProfiles({...source, agents: {entries: {max: {id: "liv"}}}}, catalog), /not an id field/);
  assert.throws(() => applyRuntimeProfiles({...source, agents: {entries: {"../max": {}}}}, catalog), /unsafe agent id/);
  assert.throws(() => applyRuntimeProfiles({...source, agents: {entries: {max: null}}}, catalog), /must be an object/);
});

test("role alternatives are ordered, independently replaceable and scoped", () => {
  const policy = loadProfilePolicy(templatePath);
  policy.fallbackProfiles = ["codex-astra-high"];
  policy.agents.liv.fallbackProfiles = ["codex-astra-high", "claude-sonnet-high"];
  policy.agents.max.workerFallbackProfiles = ["codex-astra-high"];
  policy.agents.max.fallbackProfiles = [];
  const {defaults, list: [liv, max]} = applyRuntimeProfiles(source, policy).agents;
  assert.deepEqual(defaults.model.fallbacks, ["openai/gpt-6-astra"]);
  assert.deepEqual(liv.model.fallbacks, ["openai/gpt-6-astra", "anthropic/claude-sonnet-5-5"]);
  assert.deepEqual(max.model.fallbacks, []);
  assert.deepEqual(max.subagents, {model: {primary: policy.profiles[policy.agents.max.workerProfile].model, fallbacks: ["openai/gpt-6-astra"]}, thinking: "medium"});
  for (const change of [{dataScope: "tier-0"}, {permissions: "elevated"}, {workspace: "none"}, {enabled: false}, {authProfile: "openai:other"}]) {
    const bad = structuredClone(policy);
    Object.assign(bad.profiles["codex-astra-high"], change);
    assert.throws(() => applyRuntimeProfiles(source, bad), /fallback/);
  }
  for (const bad of ["unknown", ["unknown"], ["claude-fable-high"], ["codex-astra-high", "codex-astra-low"]]) {
    policy.agents.liv.fallbackProfiles = bad;
    assert.throws(() => applyRuntimeProfiles(source, policy), /fallback|repeats model/);
  }
});

test("omitting worker policy leaves child selection to the gateway", () => {
  const policy = loadProfilePolicy(templatePath);
  for (const entry of Object.values(policy.agents)) {
    delete entry.workerProfile;
    delete entry.workerFallbackProfiles;
  }
  const {agents} = applyRuntimeProfiles(source, policy);
  for (const agent of agents.list) {
    assert.equal(agent.subagents?.model, undefined);
    assert.equal(agent.subagents?.thinking, undefined);
    assert.equal(agent.model.primary, policy.profiles[policy.agents[agent.id].defaultProfile].model);
  }
});
