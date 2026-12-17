import test from 'node:test';
import assert from 'node:assert/strict';
import {SlackPoster} from './intake.mjs';
import {captureForm, fixture} from './fixture.mjs';

// A diagnostic is a dictated note marked `diagnostic`; `at` is its capture time.
const note = (text, at, fields = {}) => captureForm({audio: null, text, context: 'diagnostic', capturedAt: at, ...fields});
const roots = (posts) => posts.filter(post => post.part === 'root');
const later = (intake) => { intake.now = () => new Date('2026-11-09T12:00:00Z'); };

test('diagnostics from one device on one day collect in the first one\'s thread and session', async () => {
  const {intake, posts, calls, logs} = fixture();
  const ids = [];
  for (const [text, at] of [['first note about the sync light', '2026-11-06T11:01:00-05:00'], ['second note', '2026-11-06T11:02:00-05:00'], ['third note', '2026-11-06T11:03:00-05:00']]) {
    ids.push((await intake.accept(note(text, at))).captureId);
    await intake.drain();
  }
  await intake.idle();
  assert.equal(roots(posts).length, 1, 'only the first diagnostic opens a root');
  assert.equal(roots(posts)[0].text, 'Diagnostics · first note about the sync light', 'the root says it collects diagnostics');
  const replies = posts.filter(post => post.part === 'transcript');
  assert.deepEqual(replies.map(post => post.threadTs), ['1793.1', '1793.1', '1793.1']);
  assert.deepEqual(replies.map(post => post.text.split('\n\n').slice(0, 2)), [['📱 · Diagnostic', 'first note about the sync light'], ['📱 · Diagnostic', 'second note'], ['📱 · Diagnostic', 'third note']]);
  assert.equal(calls.length, 3);
  assert.deepEqual([...new Set(calls.map(([, params]) => params.sessionKey))], ['agent:liv:slack:channel:c0inbox:thread:1793.1']);
  assert.deepEqual(calls.map(([, params]) => [params.threadId, params.idempotencyKey]), ids.map(id => ['1793.1', `voice-intake:${id}`]));
  for (const id of ids) assert.deepEqual([intake.store.get(id).state, intake.store.get(id).channel_id, intake.store.get(id).root_ts], ['dispatched', 'C0INBOX', '1793.1']);
  assert.deepEqual(logs.filter(entry => entry.event.startsWith('capture_')).map(entry => entry.event).sort(), ['capture_joined', 'capture_joined', 'capture_retitled', 'capture_rooted']);
  assert.equal(intake.store.get(ids[0]).summary, 'Book vet for Pepe', 'the first note retitles its own root, no later note does');
});

test('diagnostics that arrive together still join one thread', async () => {
  const {intake, posts, calls} = fixture();
  for (const minute of ['01', '02', '03']) await intake.accept(note(`note ${minute}`, `2026-11-06T11:${minute}:00-05:00`));
  await intake.drain();
  assert.equal(roots(posts).length, 1);
  assert.equal(new Set(calls.map(([, params]) => params.sessionKey)).size, 1);
  assert.equal(calls.length, 3);
});

test('another device, another model, or the next local day opens its own root', async () => {
  const {intake, posts, calls} = fixture({config: {timeZone: 'America/New_York'}});
  later(intake);
  const sent = [
    note('phone', '2026-11-06T22:00:00-05:00'),
    note('same phone', '2026-11-06T22:30:00-05:00'),
    note('other name', '2026-11-06T22:31:00-05:00', {deviceName: 'Ariel’s iPad'}),
    note('other model', '2026-11-06T22:32:00-05:00', {deviceModel: 'iPad'}),
    // 2026-11-07T04:30Z and 05:30Z are one UTC day, but 23:30 and 00:30 in New York.
    note('late evening', '2026-11-06T23:30:00-05:00'),
    note('after midnight', '2026-11-07T00:30:00-05:00'),
    note('after midnight too', '2026-11-07T00:40:00-05:00'),
  ];
  for (const form of sent) { await intake.accept(form); await intake.drain(); }
  assert.deepEqual(roots(posts).map(post => post.text), ['Diagnostics · phone', 'Diagnostics · other name', 'Diagnostics · other model', 'Diagnostics · after midnight']);
  const threads = posts.filter(post => post.part === 'transcript').map(post => post.threadTs), order = [...new Set(threads)];
  assert.deepEqual(threads.map(thread => order.indexOf(thread)), [0, 0, 1, 2, 0, 3, 3]);
  assert.equal(new Set(calls.map(([, params]) => params.sessionKey)).size, 4);

  const utc = fixture();
  later(utc.intake);
  for (const form of [note('a', '2026-11-06T23:30:00-05:00'), note('b', '2026-11-07T00:30:00-05:00')]) { await utc.intake.accept(form); await utc.intake.drain(); }
  assert.equal(roots(utc.posts).length, 1, 'with no time zone the day is the UTC day');
});

test('captures with any other context, or none, still open their own roots and never join', async () => {
  const {intake, posts, calls} = fixture();
  const forms = [
    note('diagnostic', '2026-11-06T11:00:00-05:00'),
    captureForm({audio: null, text: 'journal entry', context: 'journal', capturedAt: '2026-11-06T11:01:00-05:00'}),
    captureForm({audio: null, text: 'a plain note', capturedAt: '2026-11-06T11:02:00-05:00'}),
    captureForm({audio: null, text: 'another plain note', capturedAt: '2026-11-06T11:03:00-05:00'}),
    captureForm({audio: null, text: 'a custom context', context: 'garden', capturedAt: '2026-11-06T11:04:00-05:00'}),
  ];
  for (const form of forms) { await intake.accept(form); await intake.drain(); }
  assert.deepEqual(roots(posts).map(post => post.text), ['Diagnostics · diagnostic', 'journal entry', 'a plain note', 'another plain note', 'a custom context']);
  assert.equal(new Set(calls.map(([, params]) => params.sessionKey)).size, 5);
});

test('a diagnostic joins a thread the instance maps to another agent in the same session', async () => {
  const {intake, calls} = fixture({config: {contexts: {diagnostic: 'max'}}});
  for (const minute of ['01', '02']) { await intake.accept(note(`note ${minute}`, `2026-11-06T11:${minute}:00-05:00`)); await intake.drain(); }
  assert.deepEqual(calls.map(([, params]) => [params.agentId, params.sessionKey]), Array(2).fill(['max', 'agent:max:slack:channel:c0inbox:thread:1793.1']));
});

test('a diagnostic waits for an earlier one still unrooted, and stops waiting when that one is held', async () => {
  let down = true;
  const posts = [];
  const {intake, calls} = fixture({slack: {post: async (args) => { if (down && !args.threadTs) throw new Error('slack down'); posts.push(args); return {channelId: 'C0INBOX', ts: `1793.${posts.length}`}; }, update: async () => ({})}});
  const first = await intake.accept(note('first note', '2026-11-06T11:01:00-05:00'));
  const second = await intake.accept(note('second note', '2026-11-06T11:02:00-05:00'));
  await intake.drain();
  assert.deepEqual([intake.store.get(first.captureId).attempts, intake.store.get(second.captureId).attempts, intake.store.get(second.captureId).state], [1, 0, 'transcribed'], 'the second waits and is not penalized');
  down = false;
  await intake.drain();
  assert.deepEqual([roots(posts).length, calls.length, intake.store.get(second.captureId).root_ts], [1, 2, intake.store.get(first.captureId).root_ts], 'once the first is rooted the second joins it in the same pass');

  const stuck = fixture({config: {maxAttempts: 1}, slack: {post: async (args) => { if (!args.threadTs && args.text.includes('first')) throw new Error('slack down'); stuck.posts.push(args); return {channelId: 'C0INBOX', ts: `1793.${stuck.posts.length}`}; }, update: async () => ({})}});
  stuck.posts = [];
  const held = await stuck.intake.accept(note('first note', '2026-11-06T11:01:00-05:00'));
  const next = await stuck.intake.accept(note('second note', '2026-11-06T11:02:00-05:00'));
  await stuck.intake.drain();
  assert.equal(stuck.intake.store.get(held.captureId).state, 'held');
  await stuck.intake.drain();
  assert.equal(roots(stuck.posts)[0].text, 'Diagnostics · second note', 'a held diagnostic never blocks the next one');
  assert.equal(stuck.intake.store.get(next.captureId).state, 'dispatched');
});

// A Slack that keeps its messages, so the real poster can reconcile by metadata. `lose` names posts whose response is lost after Slack stored them.
function slackApi({lose = () => false, delayMs = 0} = {}) {
  const messages = [];
  const call = async (method, token, args) => {
    if (method === 'auth.test') return {user_id: 'ULIV'};
    if (method === 'conversations.info') return {channel: {name: 'inbox', is_member: true}};
    if (method === 'conversations.history') return {messages: messages.filter(message => !message.thread_ts)};
    if (method === 'conversations.replies') return {messages: messages.filter(message => message.ts === args.ts || message.thread_ts === args.ts)};
    if (method === 'chat.update') return {ts: args.ts};
    if (delayMs) await new Promise(resolve => setTimeout(resolve, delayMs));
    const message = {user: 'ULIV', ts: `1793.${messages.length + 1}`, thread_ts: args.thread_ts, text: args.text, metadata: JSON.parse(args.metadata)};
    messages.push(message);
    if (lose(args)) throw new Error('response lost');
    return {channel: 'C0INBOX', ts: message.ts};
  };
  const poster = new SlackPoster({channel: {channelId: 'C0INBOX', name: 'inbox'}, token: 'bot', call});
  return {messages, poster};
}

test('a retried or replayed diagnostic posts once and opens no second root', async () => {
  const lostOnce = new Set(['root', 'second note']);
  const lose = (args) => { const key = args.thread_ts ? args.text.includes('second note') && 'second note' : 'root'; return key && lostOnce.delete(key); };
  const api = slackApi({lose});
  await api.poster.verify();
  const {intake, calls} = fixture({slack: api.poster});
  const first = await intake.accept(note('first note', '2026-11-06T11:01:00-05:00'));
  const second = await intake.accept(note('second note', '2026-11-06T11:02:00-05:00'));
  for (let i = 0; i < 4; i++) await intake.drain();
  await intake.idle();
  assert.equal(lostOnce.size, 0, 'the first root response and the second reply response were lost once each');
  assert.equal((await intake.accept(note('second note', '2026-11-06T11:02:00-05:00'))).status, 'duplicate', 'a replayed upload is the same capture');
  await intake.drain();
  const posted = api.messages.map(message => message.metadata.event_payload.marker);
  assert.equal(new Set(posted).size, posted.length, 'no post was made twice');
  assert.equal(api.messages.filter(message => !message.thread_ts).length, 1, 'one root');
  assert.equal(api.messages.filter(message => message.thread_ts).length, 2, 'one reply each');
  assert.equal(calls.length, 2);
  assert.equal(intake.store.get(first.captureId).root_ts, intake.store.get(second.captureId).root_ts);
  assert.equal(intake.store.get(second.captureId).state, 'dispatched');
});

test('two first diagnostics at once open one root: the worker is serial and roots a row before starting the next', async () => {
  const api = slackApi({delayMs: 20});
  await api.poster.verify();
  const {intake, calls} = fixture({slack: api.poster});
  await Promise.all([intake.accept(note('one', '2026-11-06T11:01:00-05:00')), intake.accept(note('two', '2026-11-06T11:01:01-05:00'))]);
  await Promise.all([intake.drain(), intake.drain(), intake.drain()]);
  assert.equal(api.messages.filter(message => !message.thread_ts).length, 1);
  assert.equal(api.messages.filter(message => message.thread_ts).length, 2);
  assert.equal(new Set(calls.map(([, params]) => params.sessionKey)).size, 1);
  assert.equal(calls.length, 2);
});
