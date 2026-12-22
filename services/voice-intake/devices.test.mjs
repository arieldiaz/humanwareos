import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import {createHash, generateKeyPairSync, sign} from 'node:crypto';
import {existsSync, mkdtempSync, readFileSync, readdirSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {DatabaseSync} from 'node:sqlite';
import {Store} from './intake.mjs';
import {Devices, TICKET_SECONDS, canonicalPairing, canonicalRequest} from './devices.mjs';
import {audioHandler, captureHandler} from './server.mjs';
import {NOW, captureForm, fixture, itemForm} from './fixture.mjs';

const PRIVATE = 'https://os.example.test';
const CAPTURE = 'https://intake.example.test';
const sha256 = (bytes) => createHash('sha256').update(bytes).digest('hex');
const b64 = (value) => Buffer.from(JSON.stringify(value)).toString('base64url');
const jwt = (claims) => `${b64({alg: 'RS256'})}.${b64(claims)}.c2ln`;

// A throwaway P-256 key, as a device makes one.
function deviceKey() {
  const {publicKey, privateKey} = generateKeyPairSync('ec', {namedCurve: 'P-256'});
  return {publicKey: publicKey.export({format: 'der', type: 'spki'}).toString('base64'), privateKey};
}

async function serve(handler, run) {
  const server = http.createServer(handler);
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  try { return await run(`http://127.0.0.1:${server.address().port}`); } finally { server.closeAllConnections(); server.close(); }
}

// One service: the capture listener and the private listener over the same ledger.
async function service(run, {clock, captureOptions = {}, privateOrigin = PRIVATE, captureOrigin = CAPTURE} = {}) {
  const env = fixture();
  let now = clock ?? NOW.getTime();
  const devices = new Devices(env.intake.store.db, {now: () => new Date(now)});
  const spoolDir = join(env.root, 'spool');
  const logs = [];
  const log = (entry) => logs.push(entry);
  await serve(captureHandler(env.intake, {maxBytes: 4096, spoolDir, devices, log, ...captureOptions}), (capture) =>
    serve(audioHandler(env.intake, {devices, privateOrigin, captureOrigin, log}), (manage) =>
      run({...env, devices, capture, manage, spoolDir, logs, advance: (ms) => { now += ms; }})));
}

const ticketFrom = (manage, headers = {}) => fetch(`${manage}/devices/ticket`, {method: 'POST', body: '{}',
  headers: {'content-type': 'application/json', origin: PRIVATE, 'sec-fetch-site': 'same-origin', ...headers}});

// What the app does: generate a key, prove it holds it, post it with the ticket.
async function pairDevice(manage, {ticket, key = deviceKey(), name = 'Test Mac', model = 'Mac15,3', proofKey} = {}) {
  ticket ??= (await (await ticketFrom(manage)).json()).ticket;
  const proof = sign('sha256', Buffer.from(canonicalPairing({ticket, publicKey: key.publicKey})), (proofKey ?? key).privateKey).toString('base64');
  const response = await fetch(`${manage}/devices/pair`, {method: 'POST', headers: {'content-type': 'application/json'},
    body: JSON.stringify({ticket, publicKey: key.publicKey, proof, name, model})});
  return {response, body: await response.json(), key, ticket};
}

// A capture signed the way HumanwareKit signs one.
async function signed(form, {id, key}, {path = '/device/capture', contentLength} = {}) {
  const request = new Request('http://x/', {method: 'POST', body: form});
  const body = Buffer.from(await request.arrayBuffer());
  const contentType = request.headers.get('content-type');
  const digest = sha256(body);
  const message = canonicalRequest({method: 'POST', path, deviceId: id, contentType, contentLength: contentLength ?? body.length, digest});
  return {body, headers: {'content-type': contentType, 'x-humanware-device': id, 'x-humanware-content-sha256': digest,
    'x-humanware-signature': sign('sha256', Buffer.from(message), key.privateKey).toString('base64')}};
}
const postSigned = async (capture, {body, headers}, extra = {}) => {
  const response = await fetch(`${capture}/device/capture`, {method: 'POST', body, headers: {...headers, ...extra}});
  return {status: response.status, body: await response.json()};
};

// Sends the headers and a first piece of a much larger declared body, then waits:
// an answer that arrives now was decided without the body.
function partial(base, headers, {declared = 60_000, sent = 1024} = {}) {
  return new Promise((resolve, reject) => {
    const request = http.request(`${base}/device/capture`, {method: 'POST', headers: {...headers, 'content-length': String(declared)}});
    request.on('response', (response) => {
      const chunks = [];
      response.on('data', (chunk) => chunks.push(chunk));
      response.on('end', () => { request.destroy(); resolve({status: response.status ?? response.statusCode, body: JSON.parse(Buffer.concat(chunks).toString())}); });
    });
    request.on('error', (error) => (error.code === 'ECONNRESET' || error.code === 'EPIPE' ? undefined : reject(error)));
    request.write(Buffer.alloc(sent, 0x41));
  });
}

const evidenceFiles = (root) => {
  const walk = (dir) => existsSync(dir) ? readdirSync(dir, {withFileTypes: true}).flatMap((e) => (e.isDirectory() ? walk(join(dir, e.name)) : [join(dir, e.name)])) : [];
  return walk(join(root, 'evidence'));
};
const spooled = (dir) => existsSync(dir) ? readdirSync(dir) : [];

test('a device pairs with a fresh ticket and is listed; the ticket is spent', async () => {
  await service(async ({manage, devices, logs}) => {
    const issued = await ticketFrom(manage);
    assert.equal(issued.status, 201);
    const {ticket, expiresAt} = await issued.json();
    assert.match(ticket, /^[A-Za-z0-9_-]{43}$/);
    assert.equal(Date.parse(expiresAt) - NOW.getTime(), TICKET_SECONDS * 1000);
    const {response, body, key} = await pairDevice(manage, {ticket});
    assert.equal(response.status, 201);
    assert.match(body.deviceId, /^[0-9a-f]{32}$/);
    assert.equal(body.captureUrl, `${CAPTURE}/device/capture`);
    const listed = await (await fetch(`${manage}/devices/list`)).json();
    assert.deepEqual(listed.devices.map(d => [d.id, d.name, d.model, d.pairedAt, d.lastCaptureAt, d.revokedAt]),
      [[body.deviceId, 'Test Mac', 'Mac15,3', NOW.toISOString(), null, null]]);
    assert.equal(listed.pairing, true);
    assert.equal(devices.get(body.deviceId).public_key, key.publicKey, 'only the public key is stored');
    const stored = JSON.stringify(devices.db.prepare('SELECT * FROM pairing_tickets').all());
    assert(!stored.includes(ticket), 'tickets are stored only as digests');
    assert(!JSON.stringify(logs).includes(ticket));
  });
});

test('a ticket pairs once: reuse, expiry, an unknown ticket and a wrong proof are refused', async () => {
  await service(async ({manage, advance}) => {
    const first = await pairDevice(manage);
    assert.equal(first.response.status, 201);
    const reused = await pairDevice(manage, {ticket: first.ticket});
    assert.deepEqual([reused.response.status, reused.body.error], [403, 'invalid_ticket']);
    const unknown = await pairDevice(manage, {ticket: 'A'.repeat(43)});
    assert.deepEqual([unknown.response.status, unknown.body.error], [403, 'invalid_ticket']);
    const {ticket} = await (await ticketFrom(manage)).json();
    const wrongProof = await pairDevice(manage, {ticket, proofKey: deviceKey()});
    assert.deepEqual([wrongProof.response.status, wrongProof.body.error], [400, 'invalid_proof'], 'a device must hold the key it registers');
    advance(TICKET_SECONDS * 1000);
    const expired = await pairDevice(manage, {ticket});
    assert.deepEqual([expired.response.status, expired.body.error], [403, 'invalid_ticket']);
    const notKey = await fetch(`${manage}/devices/pair`, {method: 'POST', headers: {'content-type': 'application/json'},
      body: JSON.stringify({ticket, publicKey: Buffer.alloc(91).toString('base64'), proof: 'AAAAAAAAAAAAAAAAAAAA', name: 'x', model: 'y'})});
    assert.equal(notKey.status, 400);
  });
});

test('a ticket survives a restart and is still single use after it', () => {
  const root = mkdtempSync(join(tmpdir(), 'voice-intake-tickets-'));
  const path = join(root, 'captures.sqlite3');
  let store = new Store(path);
  const {ticket} = new Devices(store.db).mint();
  store.close();
  const key = deviceKey();
  const pair = (devices) => devices.pair({ticket, publicKey: key.publicKey, name: 'Test Mac', model: 'Mac',
    proof: sign('sha256', Buffer.from(canonicalPairing({ticket, publicKey: key.publicKey})), key.privateKey).toString('base64')});
  store = new Store(path);
  assert.match(pair(new Devices(store.db)).deviceId, /^[0-9a-f]{32}$/);
  store.close();
  store = new Store(path);
  assert.deepEqual(pair(new Devices(store.db)), {error: 'invalid_ticket'});
  store.close();
});

test('only the private origin\'s own page can ask for a ticket or revoke, and a browser never pairs', async () => {
  await service(async ({manage}) => {
    assert.equal((await ticketFrom(manage, {origin: 'https://evil.example'})).status, 403);
    assert.equal((await ticketFrom(manage, {'sec-fetch-site': 'cross-site'})).status, 403);
    assert.equal((await fetch(`${manage}/devices/ticket`, {method: 'POST', body: '{}', headers: {'content-type': 'application/json'}})).status, 403, 'no Origin, no ticket');
    assert.equal((await ticketFrom(manage, {'content-type': 'text/plain'})).status, 415, 'a form a page could send without preflight is refused');
    const {body} = await pairDevice(manage);
    const revoke = (headers) => fetch(`${manage}/devices/revoke`, {method: 'POST', body: JSON.stringify({id: body.deviceId}), headers: {'content-type': 'application/json', ...headers}});
    assert.equal((await revoke({origin: 'https://evil.example'})).status, 403);
    assert.equal((await revoke({})).status, 403);
    const {ticket} = await (await ticketFrom(manage)).json();
    const fromPage = await fetch(`${manage}/devices/pair`, {method: 'POST', headers: {'content-type': 'application/json', origin: PRIVATE}, body: JSON.stringify({ticket})});
    assert.equal(fromPage.status, 403);
    assert.equal((await fetch(`${manage}/devices/list`, {method: 'OPTIONS'})).headers.get('access-control-allow-origin'), null, 'no preflight is ever granted');
  });
});

test('pairing is refused when the instance names no capture origin, and the page is told', async () => {
  await service(async ({manage}) => {
    assert.deepEqual([(await ticketFrom(manage)).status], [503]);
    assert.equal((await (await fetch(`${manage}/devices/list`)).json()).pairing, false);
  }, {captureOrigin: null});
});

test('the public capture listener answers no pairing or device-management route', async () => {
  await service(async ({capture, manage}) => {
    for (const [method, path] of [['GET', '/devices'], ['GET', '/devices/'], ['GET', '/devices/list'], ['POST', '/devices/ticket'], ['POST', '/devices/pair'],
      ['POST', '/devices/revoke'], ['GET', '/devices/devices.js'], ['GET', '/device/capture'], ['GET', '/audio/x']]) {
      const response = await fetch(`${capture}${path}`, {method, ...(method === 'POST' ? {body: '{}', headers: {'content-type': 'application/json', origin: PRIVATE}} : {})});
      assert.equal(response.status, 404, `${method} ${path}`);
    }
    assert.equal((await fetch(`${manage}/device/capture`, {method: 'POST', body: 'x'})).status, 404, 'and the private listener takes no captures');
  });
});

test('the Devices page is served by the private listener under a strict policy', async () => {
  await service(async ({manage}) => {
    const redirect = await fetch(`${manage}/devices`, {redirect: 'manual'});
    assert.deepEqual([redirect.status, redirect.headers.get('location')], [308, 'devices/']);
    const page = await fetch(`${manage}/devices/`);
    assert.equal(page.status, 200);
    assert.match(page.headers.get('content-security-policy'), /default-src 'none'.*connect-src 'self'.*frame-ancestors 'none'/);
    assert.match(await page.text(), /Add this Mac/);
    for (const asset of ['devices.js', 'view.js', 'devices.css']) assert.equal((await fetch(`${manage}/devices/${asset}`)).status, 200, asset);
    assert.equal((await fetch(`${manage}/devices/../server.mjs`)).status, 404);
  });
});

test('end to end: a paired device signs a capture as the kit does, and it is accepted and recorded with its device id', async () => {
  await service(async ({manage, capture, intake, devices, root, calls, logs}) => {
    const {body: paired, key} = await pairDevice(manage);
    const device = {id: paired.deviceId, key};
    const request = await signed(itemForm({audio: null, note: 'Call the vet', client: 'macos/0.3.0 (15)'}), device);
    // An Access assertion on this path is ignored: the signature is the only credential.
    const accepted = await postSigned(capture, request, {'cf-access-jwt-assertion': jwt({common_name: 'token.access'})});
    assert.deepEqual([accepted.status, accepted.body.status, accepted.body.message], [202, 'accepted', 'Sent ✓']);
    const row = intake.store.get(accepted.body.captureId);
    assert.deepEqual([row.device_id, row.token_id, row.kind], [device.id, null, 'note']);
    const record = JSON.parse(readFileSync(evidenceFiles(root).find(f => f.endsWith('.json')), 'utf8'));
    assert.deepEqual([record.deviceId, record.tokenId], [device.id, null]);
    assert.equal(devices.get(device.id).last_capture_at, NOW.toISOString());
    assert.deepEqual(intake.store.db.prepare('SELECT id FROM voice_captures WHERE device_id=?').all(device.id).map(r => r.id), [accepted.body.captureId]);
    await intake.drain();
    assert.equal(calls.filter(([method]) => method === 'agent').length, 1);
    assert.deepEqual(logs.map(entry => entry.event), ['device_paired'], 'pairing is logged, an accepted capture is not');
  });
});

test('a replayed request is a duplicate and never a second capture or turn', async () => {
  await service(async ({manage, capture, intake, calls}) => {
    const {body: paired, key} = await pairDevice(manage);
    const request = await signed(captureForm({client: 'macos/0.3.0 (15)', shortcutVersion: null}), {id: paired.deviceId, key});
    const first = await postSigned(capture, request);
    await intake.drain();
    const again = await postSigned(capture, request);
    const later = await postSigned(capture, request);
    await intake.drain();
    assert.deepEqual([first.status, again.status, again.body.status, later.body.status], [202, 200, 'duplicate', 'duplicate']);
    assert.equal(again.body.captureId, first.body.captureId);
    assert.equal(intake.store.db.prepare('SELECT count(*) AS n FROM voice_captures').get().n, 1);
    assert.equal(calls.filter(([method]) => method === 'agent').length, 1);
  });
});

test('unknown, revoked, wrongly signed and malformed requests are refused before any body is read', async () => {
  await service(async ({manage, capture, root, spoolDir, logs, devices}) => {
    const {body: paired, key} = await pairDevice(manage);
    const good = await signed(itemForm({audio: null, note: 'hello'}), {id: paired.deviceId, key});
    const {body: other, key: otherKey} = await pairDevice(manage, {name: 'Second Mac'});
    devices.revoke(other.deviceId);
    const cases = {
      unknown_device: {...good.headers, 'x-humanware-device': 'f'.repeat(32)},
      revoked_device: (await signed(itemForm({audio: null, note: 'hello'}), {id: other.deviceId, key: otherKey})).headers,
      bad_signature: (await signed(itemForm({audio: null, note: 'hello'}), {id: paired.deviceId, key: deviceKey()})).headers,
      malformed_signature: {...good.headers, 'x-humanware-signature': 'not base64!'},
    };
    const missing = {...good.headers}; delete missing['x-humanware-signature'];
    cases.missing = missing;
    for (const [name, headers] of Object.entries(cases)) {
      const answer = await partial(capture, headers);
      assert.equal(answer.status, 401, name);
      assert.equal(answer.body.message, 'Not sent: this device is not paired', name);
    }
    assert.deepEqual(logs.filter(entry => entry.event === 'capture_rejected').map(entry => [entry.reason, entry.receivedBytes]),
      [['unknown_device', 0], ['revoked_device', 0], ['bad_signature', 0], ['malformed_signature', 0], ['malformed_signature', 0]]);
    assert.deepEqual(spooled(spoolDir), [], 'nothing was spooled');
    assert.deepEqual(evidenceFiles(root), [], 'no evidence was written');
    const line = JSON.stringify(logs);
    for (const secret of [good.headers['x-humanware-signature'], key.publicKey, 'hello']) assert(!line.includes(secret), 'no signature, key or body is logged');
  });
});

test('an Access assertion on the device path does not stand in for a signature', async () => {
  await service(async ({capture, intake}) => {
    const form = new Request('http://x/', {method: 'POST', body: itemForm({audio: null, note: 'hello'})});
    const answer = await partial(capture, {'content-type': form.headers.get('content-type'), 'cf-access-jwt-assertion': jwt({common_name: 'token.access'})});
    assert.equal(answer.status, 401);
    assert.equal(intake.store.db.prepare('SELECT count(*) AS n FROM voice_captures').get().n, 0);
  });
});

test('a device signature on /capture does not stand in for the edge or name a device', async () => {
  await service(async ({manage, capture, intake, devices}) => {
    const {body: paired, key} = await pairDevice(manage);
    const request = await signed(itemForm({audio: null, note: 'hello'}), {id: paired.deviceId, key}, {path: '/capture'});
    // /capture trusts only the edge in front of it; whatever reaches it is the edge's admission, and the device headers are not read.
    const response = await fetch(`${capture}/capture`, {method: 'POST', body: request.body, headers: request.headers});
    const {captureId} = await response.json();
    assert.equal(intake.store.get(captureId).device_id, null);
    assert.equal(devices.get(paired.deviceId).last_capture_at, null);
    // And a signature made for /capture is not valid on the device path.
    assert.equal((await postSigned(capture, request)).status, 401);
  });
});

test('a body that does not match its signature is refused after it is read and leaves nothing behind', async () => {
  await service(async ({manage, capture, intake, root, spoolDir}) => {
    const {body: paired, key} = await pairDevice(manage);
    const request = await signed(itemForm({audio: null, note: 'the signed words'}), {id: paired.deviceId, key});
    const tampered = Buffer.from(request.body.toString('latin1').replace('the signed words', 'other words here'), 'latin1');
    assert.equal(tampered.length, request.body.length);
    const answer = await postSigned(capture, {body: tampered, headers: request.headers});
    assert.deepEqual([answer.status, answer.body.error], [400, 'body_mismatch']);
    const longer = await postSigned(capture, {body: Buffer.concat([request.body, Buffer.from('x')]), headers: request.headers});
    assert.equal(longer.status, 401, 'a different length is a different signed request');
    assert.deepEqual(spooled(spoolDir), []);
    assert.deepEqual(evidenceFiles(root), []);
    assert.equal(intake.store.db.prepare('SELECT count(*) AS n FROM voice_captures').get().n, 0);
  });
});

test('revoking a device on the Devices page refuses its next request', async () => {
  await service(async ({manage, capture}) => {
    const {body: paired, key} = await pairDevice(manage);
    const device = {id: paired.deviceId, key};
    assert.equal((await postSigned(capture, await signed(itemForm({audio: null, note: 'before'}), device))).status, 202);
    const revoked = await fetch(`${manage}/devices/revoke`, {method: 'POST', body: JSON.stringify({id: device.id}),
      headers: {'content-type': 'application/json', origin: PRIVATE, 'sec-fetch-site': 'same-origin'}});
    assert.equal(revoked.status, 200);
    const after = await postSigned(capture, await signed(itemForm({audio: null, note: 'after'}), device));
    assert.deepEqual([after.status, after.body.error], [401, 'revoked_device']);
    const listed = (await (await fetch(`${manage}/devices/list`)).json()).devices;
    assert.equal(listed[0].revokedAt, NOW.toISOString());
  });
});

test('size and rate bounds: a declared length over the limit, no length, repeated failures, and too many uploads at once', async () => {
  await service(async ({manage, capture, spoolDir}) => {
    const {body: paired, key} = await pairDevice(manage);
    const device = {id: paired.deviceId, key};
    const good = await signed(itemForm({audio: null, note: 'hello'}), device);
    assert.deepEqual([(await partial(capture, good.headers, {declared: 4096 + 64 * 1024 + 1})).status], [413], 'over the limit before any body');
    const chunked = await new Promise((resolve) => {
      const request = http.request(`${capture}/device/capture`, {method: 'POST', headers: {...good.headers, 'transfer-encoding': 'chunked'}}, (response) => { response.resume(); resolve(response.statusCode); });
      request.write('x');
    });
    assert.equal(chunked, 411, 'a body of unstated length is refused');
    // Twenty failures for one device id in a minute, then its requests are refused without verifying.
    const wrong = await signed(itemForm({audio: null, note: 'hello'}), {id: device.id, key: deviceKey()});
    for (let i = 0; i < 20; i += 1) assert.equal((await partial(capture, wrong.headers)).status, 401);
    assert.equal((await partial(capture, wrong.headers)).status, 429);
    assert.deepEqual(spooled(spoolDir), []);
  }, {captureOptions: {deviceFailureLimit: 20}});

  await service(async ({manage, capture}) => {
    const {body: paired, key} = await pairDevice(manage);
    const device = {id: paired.deviceId, key};
    const slow = await signed(itemForm({audio: null, note: 'slow one'}), device);
    const held = http.request(`${capture}/device/capture`, {method: 'POST', headers: {...slow.headers, 'content-length': String(slow.body.length)}});
    held.on('error', () => {});
    held.write(slow.body.subarray(0, 10));
    await new Promise(resolve => setTimeout(resolve, 50));
    const second = await postSigned(capture, await signed(itemForm({audio: null, note: 'second'}), device));
    assert.deepEqual([second.status, second.body.error], [429, 'busy']);
    const done = new Promise(resolve => held.on('response', (response) => { response.resume(); resolve(response.statusCode); }));
    held.end(slow.body.subarray(10));
    assert.equal(await done, 202);
    assert.equal((await postSigned(capture, await signed(itemForm({audio: null, note: 'third'}), device))).status, 202, 'the slot is free again');
  }, {captureOptions: {maxDeviceUploads: 1}});
});

test('a ledger from before pairing gains the device tables and column and keeps its rows', () => {
  const root = mkdtempSync(join(tmpdir(), 'voice-intake-old-'));
  const path = join(root, 'old.sqlite3');
  const old = new DatabaseSync(path);
  old.exec(`CREATE TABLE voice_captures (id TEXT PRIMARY KEY, kind TEXT NOT NULL, device_name TEXT NOT NULL, device_model TEXT NOT NULL,
    captured_at TEXT NOT NULL, received_at TEXT NOT NULL, updated_at TEXT NOT NULL, evidence_path TEXT NOT NULL, media_type TEXT NOT NULL,
    bytes INTEGER NOT NULL, sha256 TEXT NOT NULL, state TEXT NOT NULL, reason TEXT, attempts INTEGER NOT NULL DEFAULT 0, token_id TEXT);
    INSERT INTO voice_captures (id, kind, device_name, device_model, captured_at, received_at, updated_at, evidence_path, media_type, bytes, sha256, state, token_id)
    VALUES ('a1', 'audio', 'd', 'm', 't', 't', 't', '/x', 'audio/mp4', 1, 's', 'dispatched', 'old.access');`);
  old.close();
  const store = new Store(path);
  const devices = new Devices(store.db);
  assert.deepEqual([store.get('a1').token_id, store.get('a1').device_id], ['old.access', null]);
  assert.deepEqual(devices.list(), []);
  new Devices(store.db);
  store.close();
});

// The fixture is a request HumanwareKit's own signer produced (see its DeviceSigningTests);
// the service verifies it with no Swift in the loop.
test('a capture signed by the Swift kit verifies here, byte for byte', async () => {
  const fixtureFile = JSON.parse(readFileSync(new URL('./device-signature.fixture.json', import.meta.url), 'utf8'));
  const body = Buffer.from(fixtureFile.body, 'base64');
  assert.equal(sha256(body), fixtureFile.headers['X-Humanware-Content-SHA256']);
  assert.equal(canonicalRequest({method: 'POST', path: '/device/capture', deviceId: fixtureFile.deviceId, contentType: fixtureFile.headers['Content-Type'],
    contentLength: body.length, digest: sha256(body)}), fixtureFile.canonical);
  assert.equal(canonicalPairing({ticket: fixtureFile.pairing.ticket, publicKey: fixtureFile.publicKey}), fixtureFile.pairing.canonical);
  const env = fixture();
  const devices = new Devices(env.intake.store.db, {now: () => NOW});
  const ticket = devices.mint().ticket;
  // Pair the fixture's key under the fixture's id, as the service would have.
  assert.equal(devices.pair({ticket: fixtureFile.pairing.ticket, publicKey: fixtureFile.publicKey, proof: fixtureFile.pairing.proof, name: 'x', model: 'y'}).error, 'invalid_ticket');
  env.intake.store.db.prepare('UPDATE pairing_tickets SET hash=? WHERE hash=?').run(sha256(fixtureFile.pairing.ticket), sha256(ticket));
  const {deviceId} = devices.pair({ticket: fixtureFile.pairing.ticket, publicKey: fixtureFile.publicKey, proof: fixtureFile.pairing.proof, name: 'Test Mac', model: 'Mac'});
  assert.ok(deviceId, 'the Swift proof of possession verifies');
  env.intake.store.db.prepare('UPDATE paired_devices SET id=? WHERE id=?').run(fixtureFile.deviceId, deviceId);
  await serve(captureHandler(env.intake, {devices, spoolDir: join(env.root, 'spool'), log: () => {}}), async (capture) => {
    const headers = Object.fromEntries(Object.entries(fixtureFile.headers).map(([k, v]) => [k.toLowerCase(), v]));
    const answer = await postSigned(capture, {body, headers});
    assert.deepEqual([answer.status, answer.body.status], [202, 'accepted']);
    assert.equal(env.intake.store.get(answer.body.captureId).device_id, fixtureFile.deviceId);
  });
});
