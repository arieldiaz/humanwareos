import assert from 'node:assert/strict';
import test from 'node:test';
import {registerThreadLead} from './thread-lead.mjs';

const NAMES = {ULIV: 'Liv', UMAX: 'Max'};

// What the Slack plugin hands the host for a typed message (pipeline.runtime resolveSlackMessageContent and
// prepare): rawBody renders each typed @ as "<@UID> (Name)", also when Slack sent "<@UID|name>"; commandBody
// has every <@UID> stripped. The host passes rawBody on as event.body and commandBody as event.content.
function slackForms(typed) {
  const body = typed.replace(/<@([A-Z0-9]+)(?:\|[^>]+)?>/g, (_, id) => NAMES[id] ? `<@${id}> (${NAMES[id]})` : `<@${id}>`);
  const content = body.replace(/<@[^>]+>/g, ' ').replace(/\s+/g, ' ').trim();
  return {body, content};
}

// The host runs before_dispatch for every inbound message with exactly this event and context (dispatch-from-config
// chooseDispatchRoute): no threadId and no accountId on the event; the thread root rides in the session key.
function hostCall(hooks, {accountId, channel = 'slack', conversationId = 'channel:C123', root = '1790050400.000001', messageId = root, senderId = 'UOWNER', text = '', ...rest}) {
  const sessionKey = root ? `agent:${accountId}:slack:channel:${conversationId.replace(/^channel:/, '').toLowerCase()}:thread:${root}` : `agent:${accountId}:main`;
  const base = {messageId, sessionKey, senderId, replyToId: rest.replyToId};
  return hooks.get('before_dispatch')(
    {...base, ...slackForms(text), channel, isGroup: true, timestamp: 1, ...rest},
    {...base, channelId: channel, accountId, conversationId},
  );
}

function register(overrides = {}) {
  const hooks = new Map();
  registerThreadLead({pluginConfig: {defaultSlackAccount: 'liv'}, on: (name, fn) => hooks.set(name, fn)}, {
    isExcludedChannel: channel => channel === 'CGUEST',
    botUserIds: async () => new Map([['liv', 'ULIV'], ['max', 'UMAX']]),
    ...overrides,
  });
  assert.deepEqual([...hooks.keys()], ['before_dispatch']);
  return hooks;
}

// Both identities are woken by a message in a shared thread, so a message goes to each account in turn.
function claim(overrides) {
  const hooks = register(overrides);
  const inbound = event => hostCall(hooks, event);
  inbound.message = async event => ({liv: await inbound({...event, accountId: 'liv'}), max: await inbound({...event, accountId: 'max'})});
  return inbound;
}

const QUIET = {handled: true};

test('the plugin renders a typed @ in the body and strips it from the content, for every account', () => {
  assert.deepEqual(slackForms('<@UMAX> take this'), {body: '<@UMAX> (Max) take this', content: '(Max) take this'});
  assert.deepEqual(slackForms('<@ULIV> <@UMAX|max> both'), {body: '<@ULIV> (Liv) <@UMAX> (Max) both', content: '(Liv) (Max) both'});
});

test('the default answers an unaddressed thread and the other identity stays quiet', async () => {
  const inbound = claim();
  assert.deepEqual(await inbound.message({text: 'hello'}), {liv: undefined, max: QUIET});
});

test('a message that @-names one identity wakes only that one, and it keeps the thread', async () => {
  const inbound = claim();
  assert.deepEqual(await inbound.message({text: 'thoughts, <@UMAX>?', wasMentioned: true}), {liv: QUIET, max: undefined});
  assert.deepEqual(await inbound.message({text: 'and then?'}), {liv: QUIET, max: undefined});
});

test('Slack reporting "this bot already posted here" is not a mention of the other identity', async () => {
  const inbound = claim();
  await inbound.message({text: '<@ULIV> plan this'});
  assert.deepEqual(await inbound.message({text: 'thanks', wasMentioned: true}), {liv: undefined, max: QUIET});
});

test('a plain name in a sentence, or the "(Max)" the plugin renders beside a typed @, is not a mention', async () => {
  const inbound = claim();
  assert.deepEqual(await inbound.message({text: 'Max can look later'}), {liv: undefined, max: QUIET});
  assert.deepEqual(await inbound({accountId: 'liv', text: 'ask Max', content: 'ask (Max)', body: 'ask (Max)'}), undefined);
  assert.deepEqual(await inbound({accountId: 'max', text: 'ask Max', content: 'ask (Max)', body: 'ask (Max)'}), QUIET);
});

test('only the current message counts: the stripped content and unrelated fields never name an identity', async () => {
  const inbound = claim();
  await inbound.message({text: '<@UMAX> yours'});
  // A thread starter or history that names Liv reaches the prompt separately; if it ever reached these fields as
  // content, it still must not move the lead.
  assert.deepEqual(await inbound.message({text: 'next', content: '<@ULIV> old history', threadStarterBody: '<@ULIV> start'}), {liv: QUIET, max: undefined});
});

test('naming both identities lets both answer that message, then the thread returns to its lead', async () => {
  const inbound = claim();
  await inbound.message({text: '<@UMAX> you take this'});
  assert.deepEqual(await inbound.message({text: '<@ULIV> <@UMAX|max> brainstorm this'}), {liv: undefined, max: undefined});
  assert.deepEqual(await inbound.message({text: 'more'}), {liv: QUIET, max: undefined});
});

test('direct messages are left to the host', async () => {
  const inbound = claim();
  assert.equal(await inbound({accountId: 'max', isGroup: false, text: 'hi'}), undefined);
});

test('agent-authored messages, including the close report, never trigger a run', async () => {
  const inbound = claim();
  assert.deepEqual(await inbound({accountId: 'liv', senderId: 'UMAX'}), QUIET);
  assert.deepEqual(await inbound({accountId: 'max', senderId: 'ULIV'}), QUIET);
});

test('other channels, guest channels and unknown routes are left to the host', async () => {
  const inbound = claim();
  assert.equal(await inbound({channel: 'discord', accountId: 'max'}), undefined);
  assert.equal(await inbound({conversationId: 'channel:CGUEST', accountId: 'max'}), undefined);
  assert.equal(await inbound({root: null, messageId: 'not-a-ts', accountId: 'max'}), undefined);
});

test('the thread comes from the session key, so a reply naming nobody follows the lead', async () => {
  const inbound = claim();
  const thread = {root: '1790050400.000009'};
  await inbound.message({...thread, text: '<@UMAX> take this thread'});
  assert.deepEqual(await inbound.message({...thread, messageId: '1790050500.000001', text: 'and then?'}), {liv: QUIET, max: undefined});
  assert.deepEqual(await inbound.message({root: '1790050400.000007', messageId: '1790050500.000002', text: 'another thread'}), {liv: undefined, max: QUIET});
});

test('without a thread session key the reply target names the thread', async () => {
  const hooks = register();
  const call = (accountId, text) => hooks.get('before_dispatch')(
    {messageId: '1790050600.000001', senderId: 'UOWNER', replyToId: '1790050400.000003', ...slackForms(text), channel: 'slack', isGroup: true},
    {accountId, channelId: 'slack', conversationId: 'channel:C123', sessionKey: `agent:${accountId}:main`});
  await call('max', '<@UMAX> yours');
  assert.equal(await call('max', 'next'), undefined);
  assert.deepEqual(await call('liv', 'next'), QUIET);
});

test('the host only calls inbound_claim for plugin-bound conversations, so the lead must not depend on it', () => {
  const hooks = new Map();
  registerThreadLead({on: (name, fn) => hooks.set(name, fn)}, {isExcludedChannel: () => false, botUserIds: async () => new Map()});
  assert.equal(hooks.has('inbound_claim'), false);
});

// Failing open: an identity is silenced only when the one meant to answer is known to be in the thread.

test('a thread only Max is in: a reply naming nobody is answered by Max, not dropped', async () => {
  const inbound = claim();
  for (const text of ['first', 'second']) assert.equal(await inbound({accountId: 'max', messageId: '1790050700.000001', text}), undefined);
});

test('a thread only Max is in: naming Max still makes him the lead, naming Liv wakes Liv and silences Max', async () => {
  const inbound = claim();
  assert.equal(await inbound({accountId: 'max', text: '<@UMAX> you'}), undefined);
  assert.equal(await inbound({accountId: 'max', text: 'and then?'}), undefined);
  assert.deepEqual(await inbound({accountId: 'max', text: '<@ULIV> come in'}), QUIET);
});

test('a thread where both have been seen: a reply naming nobody goes to Liv and Max is dropped', async () => {
  const inbound = claim();
  await inbound.message({text: 'hello'});
  assert.deepEqual(await inbound.message({text: 'again'}), {liv: undefined, max: QUIET});
});

test('both named in one message, then a reply naming nobody: Liv only', async () => {
  const inbound = claim();
  assert.deepEqual(await inbound.message({text: '<@ULIV> <@UMAX> both of you'}), {liv: undefined, max: undefined});
  assert.deepEqual(await inbound.message({text: 'and then?'}), {liv: undefined, max: QUIET});
});

test('after a restart nobody is silenced without an answerer, and at most one message gets two answers', async () => {
  const thread = {root: '1790050400.000020'};
  // Fresh registration: the lead and the accounts seen are forgotten, so the thread returns to its default, Liv.
  // Worst order: Max's call arrives first, Liv is not yet known to be in the thread, so Max is not silenced.
  const worst = claim();
  assert.equal(await worst({...thread, accountId: 'max', messageId: '1790050800.000001', text: 'after restart'}), undefined);
  assert.equal(await worst({...thread, accountId: 'liv', messageId: '1790050800.000001', text: 'after restart'}), undefined);
  assert.deepEqual(await worst.message({...thread, messageId: '1790050800.000002', text: 'next'}), {liv: undefined, max: QUIET});
  // Liv's call first: Max is silenced at once.
  const best = claim();
  assert.deepEqual(await best.message({...thread, messageId: '1790050800.000001', text: 'after restart'}), {liv: undefined, max: QUIET});
});

test('after a restart in a thread only Max is in, Max keeps answering', async () => {
  const inbound = claim();
  for (const messageId of ['1790050900.000001', '1790050900.000002']) assert.equal(await inbound({accountId: 'max', root: '1790050400.000030', messageId, text: 'still here'}), undefined);
});

test('the other identity seen concurrently is recorded before the first await', async () => {
  let release;
  const gate = new Promise(resolve => { release = resolve; });
  const hooks = register({botUserIds: async () => { await gate; return new Map([['liv', 'ULIV'], ['max', 'UMAX']]); }});
  const liv = hostCall(hooks, {accountId: 'liv', text: 'hello'});
  const max = hostCall(hooks, {accountId: 'max', text: 'hello'});
  release();
  assert.deepEqual([await liv, await max], [undefined, QUIET]);
});
