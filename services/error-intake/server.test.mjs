import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import {readFileSync, readdirSync} from 'node:fs';
import {join} from 'node:path';
import {errorHandler, validateConfig, verifySignature} from './server.mjs';
import {CLIENT_ID, CONFIG, SECRET, SENDER_PAYLOADS, T0, fixture, senderEvent, signErrorEvent, signedRequest} from './fixture.mjs';

async function serve(context, run) {
  const {intake, logs} = context;
  const server = http.createServer(errorHandler(intake, {credentials: {studiolinos: {clientId: CLIENT_ID, secret: SECRET}}, apps: {studiolinos: 'ready'},
    now: () => context.clock.now, log: (entry) => logs.push(entry)}));
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const post = async (request) => {
    const response = await fetch(`http://127.0.0.1:${server.address().port}/errors`, {method: 'POST', ...request});
    const body = await response.json();
    await intake.serial;
    return [response.status, body];
  };
  try { return await run(post, `http://127.0.0.1:${server.address().port}`); } finally { server.close(); }
}

test('contract: events built and signed exactly as Studiolinos sends them are accepted, and an exact replay is a duplicate', async () => {
  // The sender's signature over a fixed body and timestamp, pinned so a drift on either side fails here.
  const fixed = '{"schema":"studiolinos.error/1","app":"studiolinos"}';
  const pinned = 'v1=003dfa947a23faa87d10a7357c627353f471050474f4940869c0f840a6db11b1';
  assert.equal(await signErrorEvent(SECRET, '1797156000', fixed), pinned);
  assert.equal(verifySignature(SECRET, '1797156000', Buffer.from(fixed), pinned), true);
  assert.equal(verifySignature(SECRET, '1797156001', Buffer.from(fixed), pinned), false);
  const context = fixture();
  await serve(context, async (post) => {
    for (const payload of Object.values(SENDER_PAYLOADS)) {
      const request = await signedRequest(await senderEvent(...payload));
      assert.deepEqual(await post(request), [202, {status: 'accepted'}]);
      assert.deepEqual(await post(request), [200, {status: 'duplicate'}]);
    }
  });
  assert.equal(context.posts.filter((item) => !item.threadTs).length, 4);
  assert.equal(context.calls.length, 3, 'pages, abandoned and media investigate; browser only alerts');
});

test('a bad signature, stale timestamp, unknown client, app mismatch, oversize or invalid body is rejected with no post and no turn', async () => {
  const context = fixture();
  const event = await senderEvent(...SENDER_PAYLOADS.pages);
  const now = String(Math.floor(T0 / 1000));
  await serve(context, async (post) => {
    assert.deepEqual(await post(await signedRequest(event, {secret: 'wrong-secret'})), [401, {error: 'bad_signature'}]);
    const tampered = await signedRequest(event);
    assert.deepEqual(await post({...tampered, body: tampered.body.replace('"count":1', '"count":2')}), [401, {error: 'bad_signature'}]);
    assert.deepEqual(await post(await signedRequest(event, {timestamp: String(Number(now) - 301)})), [401, {error: 'stale_timestamp'}]);
    assert.deepEqual(await post(await signedRequest(event, {timestamp: String(Number(now) + 301)})), [401, {error: 'stale_timestamp'}]);
    assert.deepEqual(await post(await signedRequest(event, {clientId: 'other.access'})), [401, {error: 'unknown_client'}]);
    const {['cf-access-jwt-assertion']: _dropped, ...unasserted} = (await signedRequest(event)).headers;
    assert.deepEqual(await post({...(await signedRequest(event)), headers: unasserted}), [401, {error: 'unknown_client'}]);
    assert.deepEqual(await post(await signedRequest({...event, app: 'other', schema: 'other.error/1'})), [401, {error: 'app_mismatch'}]);
    assert.deepEqual(await post(await signedRequest(event, {body: `${JSON.stringify(event)}${' '.repeat(16 * 1024)}`})), [413, {error: 'oversized'}]);
    assert.deepEqual(await post(await signedRequest(event, {body: '{not json'})), [400, {error: 'invalid_json'}]);
    assert.deepEqual(await post(await signedRequest({...event, source: 'cron'})), [400, {error: 'invalid_source'}]);
    assert.deepEqual(await post(await signedRequest({...event, message: 'x'.repeat(161)})), [400, {error: 'invalid_message'}]);
    assert.deepEqual(await post(await signedRequest({...event, runIds: ['not-a-uuid']})), [400, {error: 'invalid_runIds'}]);
  });
  assert.equal(context.posts.length, 0);
  assert.equal(context.calls.length, 0);
  assert.equal(context.intake.store.db.prepare('SELECT count(*) AS n FROM error_issues').get().n, 0);
  assert.deepEqual(Object.keys(context.logs[0]).sort(), ['at', 'event', 'reason', 'status'], 'rejections log a reason code only');
});

test('nothing outside the allow-listed fields reaches Slack, the stored rows, the request record, the admission message or the log', async () => {
  const context = fixture();
  const leaks = ['kid@example.test', 'devtoken-7f3a', 'my secret dragon story', '203.0.113.7', 'Bearer sk-live'];
  const event = {...await senderEvent(...SENDER_PAYLOADS.pages), email: leaks[0], token: leaks[1], content: leaks[2], ip: leaks[3],
    headers: {authorization: leaks[4]}, prompt: {text: leaks[2]}};
  await serve(context, async (post) => assert.deepEqual(await post(await signedRequest(event)), [202, {status: 'accepted'}]));
  const db = context.intake.store.db;
  const rows = ['error_deliveries', 'error_issues', 'error_alerts'].map((table) => JSON.stringify(db.prepare(`SELECT * FROM ${table}`).all())).join('\n');
  const records = readdirSync(join(context.root, 'requests')).map((name) => readFileSync(join(context.root, 'requests', name, 'request.json'), 'utf8')).join('\n');
  const surfaces = {slack: JSON.stringify(context.posts), rows, records, admission: JSON.stringify(context.calls), log: JSON.stringify(context.logs)};
  for (const [surface, text] of Object.entries(surfaces)) for (const leak of leaks) assert.ok(!text.includes(leak), `${leak} reached ${surface}`);
  assert.deepEqual(Object.keys(JSON.parse(records).event).sort(), ['code', 'errorClass', 'fingerprint', 'kind', 'message', 'release', 'route', 'runIds', 'source', 'status', 'workload']);
  assert.equal(context.posts.length, 2);
  assert.equal(context.calls.length, 1);
});

test('health reports the ledger, readiness and each app, and fails while an alert is held', async () => {
  const context = fixture({gateway: async () => ({status: 'error'})});
  await serve(context, async (post, base) => {
    const healthy = await fetch(`${base}/health`);
    assert.deepEqual([healthy.status, await healthy.json()], [200, {sqlite: true, open: 0, held: 0, ready: true, apps: {studiolinos: 'ready'}, ok: true}]);
    await post(await signedRequest(await senderEvent(...SENDER_PAYLOADS.pages)));
    const held = await fetch(`${base}/health`);
    assert.equal(held.status, 503);
    assert.equal((await held.json()).held, 1);
    assert.equal((await fetch(`${base}/capture`, {method: 'POST'})).status, 404);
  });
});

test('configuration names a known agent, channel and environment for each app and a policy for each source', () => {
  const registry = {ops: {channelId: 'C0OPS', name: 'ops'}};
  assert.equal(validateConfig(CONFIG, registry), CONFIG);
  const app = CONFIG.apps.studiolinos;
  assert.throws(() => validateConfig({apps: {studiolinos: {...app, sources: {pages: 'page-ariel'}}}}, registry), /invalid sources/);
  assert.throws(() => validateConfig({apps: {studiolinos: {...app, slackChannel: 'inbox'}}}, registry), /invalid slackChannel/);
  assert.throws(() => validateConfig({apps: {studiolinos: {...app, env: {}}}}, registry), /invalid env/);
  assert.throws(() => validateConfig({apps: {}}, registry), /no apps/);
});
