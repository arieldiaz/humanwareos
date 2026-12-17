import assert from 'node:assert/strict';
import test from 'node:test';
import {registerThreadLead} from './thread-lead.mjs';

// The host runs before_dispatch for every inbound message with exactly this event and context (dispatch-from-config
// chooseDispatchRoute): no threadId and no accountId on the event; the thread root rides in the session key.
function hostCall(hooks, {accountId, channel = 'slack', conversationId = 'channel:C123', root = '1790050400.000001', messageId = root, senderId = 'UOWNER', content = '', body, ...rest}) {
  const sessionKey = root ? `agent:${accountId}:slack:channel:${conversationId.replace(/^channel:/, '').toLowerCase()}:thread:${root}` : `agent:${accountId}:main`;
  const base = {messageId, sessionKey, senderId, replyToId: rest.replyToId};
  return hooks.get('before_dispatch')(
    {...base, content, body: body ?? content, channel, isGroup: true, timestamp: 1, ...rest},
    {...base, channelId: channel, accountId, conversationId},
  );
}

function claim(overrides = {}) {
  const hooks = new Map();
  registerThreadLead({pluginConfig: {defaultSlackAccount: 'liv'}, on: (name, fn) => hooks.set(name, fn)}, {
    isExcludedChannel: channel => channel === 'CGUEST',
    botUserIds: async () => new Map([['liv', 'ULIV'], ['max', 'UMAX']]),
    ...overrides,
  });
  assert.deepEqual([...hooks.keys()], ['before_dispatch']);
  return event => hostCall(hooks, event);
}

test('the default answers an unaddressed thread and the other identity stays quiet', async () => {
  const inbound = claim();
  assert.equal(await inbound({accountId: 'liv'}), undefined);
  assert.deepEqual(await inbound({accountId: 'max'}), {handled: true});
});

test('a message that @-names one identity wakes only that one, and it keeps the thread', async () => {
  const inbound = claim();
  const toMax = {content: 'thoughts, <@UMAX>?', wasMentioned: true};
  assert.deepEqual(await inbound({accountId: 'liv', ...toMax}), {handled: true});
  assert.equal(await inbound({accountId: 'max', ...toMax}), undefined);
  assert.deepEqual(await inbound({accountId: 'liv', content: 'and then?'}), {handled: true});
  assert.equal(await inbound({accountId: 'max', content: 'and then?'}), undefined);
});

test('Slack reporting "this bot already posted here" is not a mention of the other identity', async () => {
  const inbound = claim();
  await inbound({accountId: 'liv', content: '<@ULIV> plan this'});
  assert.equal(await inbound({accountId: 'liv', content: 'thanks', wasMentioned: true}), undefined);
  assert.deepEqual(await inbound({accountId: 'max', content: 'thanks', wasMentioned: true}), {handled: true});
});

test('a plain name in a sentence is not a mention', async () => {
  const inbound = claim();
  assert.deepEqual(await inbound({accountId: 'max', content: 'Max can look later'}), {handled: true});
  assert.equal(await inbound({accountId: 'liv', content: 'Max can look later'}), undefined);
});

test('naming both identities lets both answer that message, then the thread returns to its lead', async () => {
  const inbound = claim();
  await inbound({accountId: 'max', content: '<@UMAX> you take this'});
  const both = {content: '<@ULIV> <@UMAX|max> brainstorm this'};
  assert.equal(await inbound({accountId: 'liv', ...both}), undefined);
  assert.equal(await inbound({accountId: 'max', ...both}), undefined);
  assert.equal(await inbound({accountId: 'max', content: 'more'}), undefined);
  assert.deepEqual(await inbound({accountId: 'liv', content: 'more'}), {handled: true});
});

test('direct messages are left to the host', async () => {
  const inbound = claim();
  assert.equal(await inbound({accountId: 'max', isGroup: false, content: 'hi'}), undefined);
});

test('agent-authored messages, including the close report, never trigger a run', async () => {
  const inbound = claim();
  assert.deepEqual(await inbound({accountId: 'liv', senderId: 'UMAX'}), {handled: true});
  assert.deepEqual(await inbound({accountId: 'max', senderId: 'ULIV'}), {handled: true});
});

test('other channels, guest channels and unknown routes are left to the host', async () => {
  const inbound = claim();
  assert.equal(await inbound({channel: 'discord', accountId: 'max'}), undefined);
  assert.equal(await inbound({conversationId: 'channel:CGUEST', accountId: 'max'}), undefined);
  assert.equal(await inbound({root: null, messageId: 'not-a-ts', accountId: 'max'}), undefined);
});

test('the thread comes from the session key, so a reply naming nobody follows the lead', async () => {
  const inbound = claim();
  await inbound({accountId: 'max', root: '1790050400.000009', content: '<@UMAX> take this thread'});
  assert.equal(await inbound({accountId: 'max', root: '1790050400.000009', messageId: '1790050500.000001', content: 'and then?'}), undefined);
  assert.deepEqual(await inbound({accountId: 'liv', root: '1790050400.000009', messageId: '1790050500.000001', content: 'and then?'}), {handled: true});
  assert.equal(await inbound({accountId: 'liv', root: '1790050400.000007', messageId: '1790050500.000002', content: 'another thread'}), undefined);
});

test('without a thread session key the reply target names the thread', async () => {
  const hooks = new Map();
  registerThreadLead({pluginConfig: {defaultSlackAccount: 'liv'}, on: (name, fn) => hooks.set(name, fn)}, {isExcludedChannel: () => false, botUserIds: async () => new Map([['liv', 'ULIV'], ['max', 'UMAX']])});
  const call = (accountId, content) => hooks.get('before_dispatch')(
    {messageId: '1790050600.000001', senderId: 'UOWNER', replyToId: '1790050400.000003', content, body: content, channel: 'slack', isGroup: true},
    {accountId, channelId: 'slack', conversationId: 'channel:C123', sessionKey: `agent:${accountId}:main`});
  await call('max', '<@UMAX> yours');
  assert.equal(await call('max', 'next'), undefined);
  assert.deepEqual(await call('liv', 'next'), {handled: true});
});

test('the host only calls inbound_claim for plugin-bound conversations, so the lead must not depend on it', () => {
  const hooks = new Map();
  registerThreadLead({on: (name, fn) => hooks.set(name, fn)}, {isExcludedChannel: () => false, botUserIds: async () => new Map()});
  assert.equal(hooks.has('inbound_claim'), false);
});
