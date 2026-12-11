import assert from 'node:assert/strict';
import test from 'node:test';
import {registerThreadLead} from './thread-lead.mjs';

function claim(overrides = {}) {
  const hooks = new Map();
  registerThreadLead({pluginConfig: {defaultSlackAccount: 'liv'}, on: (name, fn) => hooks.set(name, fn)}, {
    isExcludedChannel: channel => channel === 'CGUEST',
    botUserIds: async () => new Map([['liv', 'ULIV'], ['max', 'UMAX']]),
    ...overrides,
  });
  const inbound = hooks.get('inbound_claim');
  return (event, ctx = {}) => inbound({channel: 'slack', conversationId: 'channel:C123', threadId: '1790050400.000001', senderId: 'UOWNER', ...event}, ctx);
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

test('naming both identities lets both answer, and both keep the thread until one is named', async () => {
  const inbound = claim();
  const both = {content: '<@ULIV> <@UMAX|max> brainstorm this'};
  assert.equal(await inbound({accountId: 'liv', ...both}), undefined);
  assert.equal(await inbound({accountId: 'max', ...both}), undefined);
  assert.equal(await inbound({accountId: 'liv', content: 'more'}), undefined);
  assert.equal(await inbound({accountId: 'max', content: 'more'}), undefined);
  assert.equal(await inbound({accountId: 'max', content: '<@UMAX> just you'}), undefined);
  assert.deepEqual(await inbound({accountId: 'liv', content: 'ok'}), {handled: true});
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
  assert.equal(await inbound({threadId: undefined, messageId: 'not-a-ts', accountId: 'max'}), undefined);
});
