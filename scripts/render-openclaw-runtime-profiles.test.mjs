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
      allowedProfiles: ["native", "cursor", "cursor-deep"],
    },
    max: {defaultProfile: "native", escalationProfile: "native-deep", allowedProfiles: ["native", "native-deep", "cursor"]},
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
  assert.deepEqual(rendered.agents.list[1].models["openai/gpt-5.6-sol"].agentRuntime, {id: "openclaw"});
  assert.deepEqual(Object.keys(rendered.agents.defaults.models), ["openai/gpt-5.6-sol"]);
  assert.deepEqual(rendered.agents.defaults.models["openai/gpt-5.6-sol"], {alias: "sol", agentRuntime: {id: "openclaw"}});
  assert.deepEqual(rendered.agents.defaults.modelPolicy.allow, ["openai/gpt-5.6-sol"]);
});

test("keeps the reference instance's orchestrating roots and default worker", () => {
  const narrowing = JSON.parse(readFileSync(templatePath, "utf8"));
  const template = loadProfilePolicy(templatePath);
  const rendered = applyRuntimeProfiles(source, template);

  assert.equal(narrowing.profiles, undefined);
  assert.equal(template.defaultProfile, "codex-medium");
  assert.equal(template.profiles["native-low"].enabled, false);
  assert.equal(template.agents.liv.allowedProfiles, undefined);
  assert.deepEqual(template.allowedProfiles, ["codex-low", "codex-medium", "codex-high", "codex-astra-high", "claude-sonnet-high", "claude-fable-high"]);
  const [liv, max] = rendered.agents.list;
  assert.deepEqual(liv.runtime, {type: "embedded"});
  assert.equal(liv.model.primary, "anthropic/claude-fable-5-2");
  assert.equal(liv.thinkingDefault, "high");
  assert.deepEqual(liv.models["anthropic/claude-fable-5-2"].agentRuntime, {id: "claude-cli"});
  assert.deepEqual(liv.subagents, {model: "openai/gpt-5.6-sol", thinking: "medium"});
  assert.deepEqual(max.runtime, {type: "embedded"});
  assert.equal(max.model.primary, "openai/gpt-6-astra");
  assert.equal(max.thinkingDefault, "high");
  assert.deepEqual(max.models["openai/gpt-6-astra"].agentRuntime, {id: "codex"});
  assert.deepEqual(max.subagents, {model: "openai/gpt-5.6-sol", thinking: "medium"});
  assert.deepEqual(rendered.agents.defaults.model, {primary: "openai/gpt-5.6-sol"});
  assert.deepEqual(liv.models["openai/gpt-5.6-sol"].agentRuntime, {id: "codex"});
});

test("renders the worker profile over existing sub-agent settings and checks the allowlist", () => {
  const policy = structuredClone(catalog);
  policy.agents.max.workerProfile = "native-deep";
  const withSubagents = structuredClone(source);
  withSubagents.agents.list[1].subagents = {delegationMode: "prefer", model: "openai/old"};
  const rendered = applyRuntimeProfiles(withSubagents, policy);
  assert.deepEqual(rendered.agents.list[1].subagents, {delegationMode: "prefer", model: "openai/gpt-5.6-sol", thinking: "high"});
  assert.equal(rendered.agents.list[0].subagents, undefined);

  policy.agents.max.workerProfile = "cursor-deep";
  assert.throws(() => applyRuntimeProfiles(source, policy), /agent max cannot delegate to profile cursor-deep/);
  policy.agents.max.workerProfile = "native-deep";
  delete policy.agents.max.escalationProfile;
  policy.profiles["native-deep"].enabled = false;
  assert.throws(() => applyRuntimeProfiles(source, policy), /agent max cannot delegate to disabled profile native-deep/);
});

test("a profile's authProfile selects that account on the primary only", () => {
  const policy = structuredClone(catalog);
  policy.profiles.native.authProfile = "openai:work";
  const rendered = applyRuntimeProfiles(source, policy);
  const max = rendered.agents.list[1];
  assert.equal(max.model.primary, "openai/gpt-5.6-sol@openai:work");
  assert.deepEqual(max.models["openai/gpt-5.6-sol"].agentRuntime, {id: "openclaw"});
  assert.ok(Object.keys(max.models).every((model) => !model.includes("@")));
  assert.deepEqual(rendered.agents.defaults.modelPolicy.allow, ["openai/gpt-5.6-sol"]);
  policy.profiles.native.authProfile = "work";
  assert.throws(() => applyRuntimeProfiles(source, policy), /profile native has an invalid authProfile/);
});

test("agents without their own allowlist inherit the shared one", () => {
  const policy = structuredClone(catalog);
  policy.allowedProfiles = ["native", "native-deep"];
  delete policy.agents.max.allowedProfiles;
  const rendered = applyRuntimeProfiles(source, policy);
  assert.deepEqual(Object.keys(rendered.agents.list[1].models), ["openai/gpt-5.6-sol"]);
  delete policy.allowedProfiles;
  assert.throws(() => applyRuntimeProfiles(source, policy), /agent max has no allowed profiles/);
});

test("renders every enabled framework catalog profile", () => {
  const allowedProfiles = Object.keys(frameworkCatalog.profiles);
  const policy = mergeProfilePolicy(frameworkCatalog, {
    schemaVersion: 2,
    defaultProfile: "codex-low",
    agents: {
      liv: {defaultProfile: "codex-low", escalationProfile: "codex-high", allowedProfiles},
      max: {defaultProfile: "codex-low", escalationProfile: "codex-high", allowedProfiles},
    },
  });
  const rendered = applyRuntimeProfiles(source, policy);
  const enabledModels = new Set(allowedProfiles.filter((id) => frameworkCatalog.profiles[id].enabled !== false).map((id) => frameworkCatalog.profiles[id].model));
  assert.deepEqual(Object.keys(rendered.agents.defaults.models).sort(), [...enabledModels].sort());
  assert.equal(rendered.agents.defaults.models["anthropic/claude-fable-5-2"].agentRuntime.id, "claude-cli");
  assert.equal(rendered.agents.defaults.models["openai/gpt-6-astra"].agentRuntime.id, "codex");
  assert.equal(rendered.agents.defaults.models["xai/grok-4.7"].agentRuntime.id, "openclaw");
});

test("exposes Grok on the native OpenClaw runtime without moving any selected profile", () => {
  assert.deepEqual(
    ["grok-low", "grok-high"].map((id) => [frameworkCatalog.profiles[id].runtime, frameworkCatalog.profiles[id].harness, frameworkCatalog.profiles[id].model, frameworkCatalog.profiles[id].dataScope]),
    [["native", "openclaw", "xai/grok-4.7", "tier-2"], ["native", "openclaw", "xai/grok-4.7", "tier-2"]],
  );
  const instance = {
    schemaVersion: 2,
    defaultProfile: "codex-medium",
    agents: {
      liv: {defaultProfile: "claude-fable-high", workerProfile: "claude-sonnet-high"},
      max: {defaultProfile: "codex-astra-high", workerProfile: "codex-medium"},
    },
  };
  const base = ["codex-medium", "codex-astra-high", "claude-fable-high", "claude-sonnet-high"];
  const without = applyRuntimeProfiles(source, mergeProfilePolicy(frameworkCatalog, {...instance, allowedProfiles: base}));
  const withGrok = applyRuntimeProfiles(source, mergeProfilePolicy(frameworkCatalog, {...instance, allowedProfiles: [...base, "grok-low", "grok-high"]}));
  assert.deepEqual(withGrok.agents.defaults.models["xai/grok-4.7"], {agentRuntime: {id: "openclaw"}});
  assert.ok(withGrok.agents.defaults.modelPolicy.allow.includes("xai/grok-4.7"));
  for (const index of [0, 1]) {
    assert.deepEqual(withGrok.agents.list[index].models["xai/grok-4.7"], {agentRuntime: {id: "openclaw"}});
    const {models: withModels, ...withRest} = withGrok.agents.list[index];
    const {models: withoutModels, ...withoutRest} = without.agents.list[index];
    assert.deepEqual(withRest, withoutRest);
    assert.deepEqual(Object.keys(withModels).filter((model) => model !== "xai/grok-4.7"), Object.keys(withoutModels));
  }
  assert.deepEqual(withGrok.agents.defaults.model, without.agents.defaults.model);
  const asDefault = mergeProfilePolicy(frameworkCatalog, {...instance, allowedProfiles: [...base, "grok-high"], agents: {...instance.agents, max: {...instance.agents.max, defaultProfile: "grok-high"}}});
  assert.equal(applyRuntimeProfiles(source, asDefault).agents.list[1].model.primary, "xai/grok-4.7");
  assert.throws(() => applyRuntimeProfiles(source, mergeProfilePolicy(frameworkCatalog, {...instance, allowedProfiles: base, agents: {...instance.agents, max: {...instance.agents.max, defaultProfile: "grok-high"}}})), /agent max cannot select profile grok-high/);
});

test("instance profile overrides win over the framework catalog field by field", () => {
  const policy = mergeProfilePolicy(frameworkCatalog, {
    schemaVersion: 2,
    defaultProfile: "codex-low",
    agents: {
      liv: {defaultProfile: "codex-low", allowedProfiles: ["codex-low", "local-only"]},
      max: {defaultProfile: "local-only", allowedProfiles: ["codex-low", "local-only"]},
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

test("rejects an allowed profile that neither the catalog nor the instance defines", () => {
  const policy = mergeProfilePolicy(frameworkCatalog, {
    schemaVersion: 2,
    defaultProfile: "codex-low",
    agents: {
      liv: {defaultProfile: "codex-low", allowedProfiles: ["codex-low", "codex-mystery"]},
      max: {defaultProfile: "codex-low", allowedProfiles: ["codex-low"]},
    },
  });
  assert.throws(() => applyRuntimeProfiles(source, policy), /profile codex-mystery must be an object/);
  assert.throws(() => mergeProfilePolicy({schemaVersion: 2, profiles: {}}, {agents: {}}), /schemaVersion 1/);
});

test("exposes every allowed CLI profile through OpenClaw model visibility", () => {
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
  assert.deepEqual(Object.keys(rendered.agents.defaults.models).sort(), [
    "cursor-agent/grok-4.7-high-fast",
    "cursor-agent/grok-4.7-low-fast",
    "openai/gpt-5.6-sol",
  ]);
  assert.deepEqual(rendered.agents.defaults.modelPolicy.allow.sort(), [
    "cursor-agent/grok-4.7-high-fast",
    "cursor-agent/grok-4.7-low-fast",
    "openai/gpt-5.6-sol",
  ]);
  assert.deepEqual(rendered.agents.defaults.models["cursor-agent/grok-4.7-high-fast"].agentRuntime, {id: "cursor-agent"});
  assert.equal(rendered.agents.defaults.models["local/fallback"], undefined);
});

test("rejects a profile outside the agent allowlist", () => {
  const invalid = structuredClone(catalog);
  invalid.agents.liv.allowedProfiles = ["native"];
  assert.throws(() => applyRuntimeProfiles(source, invalid), /cannot select profile cursor/);
});

test("rejects a disabled selected profile", () => {
  const invalid = structuredClone(catalog);
  invalid.profiles.cursor.enabled = false;
  assert.throws(() => applyRuntimeProfiles(source, invalid), /cannot select disabled profile cursor/);
});

test("rejects an escalation profile outside the agent allowlist", () => {
  const invalid = structuredClone(catalog);
  invalid.agents.liv.allowedProfiles = ["native", "cursor"];
  assert.throws(() => applyRuntimeProfiles(source, invalid), /cannot escalate to profile cursor-deep/);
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
    writeFileSync(profilesPath, JSON.stringify(catalog));

    const result = spawnSync(process.execPath, [linkedScript, sourcePath, profilesPath, outputPath, directory], {encoding: "utf8"});
    assert.equal(result.status, 0, result.stderr);
    const rendered = JSON.parse(readFileSync(outputPath, "utf8"));
    assert.equal(rendered.agents.list[0].runtime.type, "acp");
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
  assert.deepEqual(rendered.agents.entries.max.models["openai/gpt-6-astra"].agentRuntime, {id: "codex"});
  assert.deepEqual(canonical, original);
});

test("rejects ambiguous or invalid agent identities before rendering", () => {
  assert.throws(() => applyRuntimeProfiles({...source, agents: {...source.agents, entries: {max: {}}}}, catalog), /both agents.entries and agents.list/);
  assert.throws(() => applyRuntimeProfiles({...source, agents: {entries: {max: {id: "liv"}}}}, catalog), /not an id field/);
  assert.throws(() => applyRuntimeProfiles({...source, agents: {entries: {"../max": {}}}}, catalog), /unsafe agent id/);
  assert.throws(() => applyRuntimeProfiles({...source, agents: {entries: {max: null}}}, catalog), /must be an object/);
});
