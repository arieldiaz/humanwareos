import assert from 'node:assert/strict';
import test from 'node:test';
import {configuredRuntime, knownModels, applySessionSelection, resolveRequestedModel, switchModelTool} from './switch-model-tool.mjs';

// The shape render-openclaw-runtime-profiles.mjs produces: the instance's aliased models plus one runtime rule per provider.
const config = {
  agents: {
    defaults: {
      models: {'openai/gpt-5.6-sol': {alias: 'sol'}, 'anthropic/claude-fable-5-1': {alias: 'fable'}, 'openai/gpt-5.6-luna': {alias: 'luna'}, 'openai/*': {agentRuntime: {id: 'codex'}}, 'anthropic/*': {agentRuntime: {id: 'claude-cli'}}},
      modelPolicy: {},
    },
    entries: {liv: {}},
  },
};
const context = {sessionKey: 'agent:liv:slack:channel:c123:thread:1790050400.000001', agentId: 'liv', senderIsOwner: true, assertInvocationCurrent: () => {}};

test('known models come from the model table with their aliases and the harness of their provider', () => {
  assert.deepEqual(knownModels(config, 'LIV'), [
    {ref: 'openai/gpt-5.6-sol', alias: 'sol', harness: 'codex'},
    {ref: 'anthropic/claude-fable-5-1', alias: 'fable', harness: 'claude-cli'},
    {ref: 'openai/gpt-5.6-luna', alias: 'luna', harness: 'codex'},
  ]);
  assert.equal(configuredRuntime(config, undefined, 'anthropic/claude-opus-5'), 'claude-cli', 'a model with no entry follows its provider');
  assert.equal(configuredRuntime(config, undefined, 'ollama/qwen3'), undefined);
  const exact = {agents: {defaults: {models: {'anthropic/*': {agentRuntime: {id: 'claude-cli'}}, 'anthropic/claude-haiku-5-5': {agentRuntime: {id: 'openclaw'}}}}}};
  assert.equal(configuredRuntime(exact, undefined, 'anthropic/claude-haiku-5-5'), 'openclaw', 'an exact entry wins');
  const models = knownModels(config, 'liv');
  assert.equal(resolveRequestedModel(models, 'Fable').ref, 'anthropic/claude-fable-5-1');
  assert.equal(resolveRequestedModel(models, 'anthropic/claude-fable-5-1').alias, 'fable');
  assert.equal(resolveRequestedModel(models, 'gpt-5.6-sol').alias, 'sol');
  assert.equal(resolveRequestedModel(models, 'luna').ref, 'openai/gpt-5.6-luna');
  assert.equal(resolveRequestedModel(models, 'opus'), undefined, 'not aliased; /model takes the exact reference');
  assert.equal(resolveRequestedModel(models, ''), undefined);
});

test('a prose switch persists the selection the native /model command writes', async () => {
  const applied = [];
  const tool = switchModelTool(context, {config, apply: async selection => {applied.push(selection);}});
  assert.equal(tool.name, 'switch_model');
  assert.match(tool.description, /fable \(anthropic\/claude-fable-5-1\)/);
  const result = await tool.execute('call-1', {model: 'fable', reasoning: 'high'});
  assert.equal(result.isError, undefined);
  assert.match(result.content[0].text, /Switched to anthropic\/claude-fable-5-1 on claude-cli, reasoning high/);
  assert.deepEqual(applied, [{config, sessionKey: context.sessionKey, agentId: 'liv', provider: 'anthropic', model: 'claude-fable-5-1', reasoning: 'high'}]);
});

test('unknown models and stale invocations are refused without a write', async () => {
  const applied = [];
  const options = {config, apply: async selection => {applied.push(selection);}};
  assert.match((await switchModelTool(context, options).execute('c', {model: 'gemini'})).content[0].text, /Unknown model "gemini"/);
  assert.equal((await switchModelTool({...context, assertInvocationCurrent: () => { throw new Error('stale'); }}, options).execute('c', {model: 'sol'})).isError, true);
  assert.deepEqual(applied, []);
  assert.equal(switchModelTool({agentId: 'liv'}, options), undefined, 'no session, no tool');
  assert.equal(switchModelTool(context, {config: {}, apply: options.apply}), undefined, 'no model table, no tool');
});

test('the session entry gets the override fields and loses the stale runtime model', async () => {
  const writes = [];
  const sdk = {
    resolveStorePath: (store, {agentId}) => `/store/${agentId}.json`,
    updateSessionStoreEntry: async ({sessionKey, storePath, update}) => {
      const next = update({sessionId: 's1', model: 'claude-opus-5-5', modelProvider: 'anthropic', contextTokens: 200000, thinkingLevel: 'low'});
      writes.push({sessionKey, storePath, next});
      return next;
    },
  };
  await applySessionSelection({config: {}, sessionKey: context.sessionKey, agentId: 'liv', provider: 'anthropic', model: 'claude-fable-5-1', reasoning: 'high'}, sdk);
  const [{sessionKey, storePath, next}] = writes;
  assert.equal(sessionKey, context.sessionKey);
  assert.equal(storePath, '/store/liv.json');
  assert.equal(next.sessionId, 's1');
  assert.equal(next.providerOverride, 'anthropic');
  assert.equal(next.modelOverride, 'claude-fable-5-1');
  assert.equal(next.modelOverrideSource, 'user');
  assert.equal(next.liveModelSwitchPending, true);
  assert.equal(next.thinkingLevel, 'high');
  assert.equal('model' in next, false);
  assert.equal('contextTokens' in next, false);
  await assert.rejects(applySessionSelection({config: {}, sessionKey: 'agent:liv:main', agentId: 'liv', provider: 'openai', model: 'gpt-5.6-sol'}, {...sdk, updateSessionStoreEntry: async () => null}), /not in the store/);
});
