import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import net from 'node:net';
import {execFileSync} from 'node:child_process';
import {createHash, generateKeyPairSync, sign} from 'node:crypto';
import {chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, statSync, writeFileSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {Devices, canonicalPairing, canonicalRequest, deviceVideoUrl} from './devices.mjs';
import {REPLY_RULE} from './intake.mjs';
import {audioHandler, captureHandler} from './server.mjs';
import {fixture} from './fixture.mjs';
import {VideoSessions, formatDuration, movieType, parseManifest, speedFor, videoHandler} from './video.mjs';

const PRIVATE = 'https://os.example.test';
// The path a device signs: the private route's prefix included, which the listener never sees.
const SIGNED = deviceVideoUrl(`${PRIVATE}/voice-intake/devices/`).pathname;
const SID = 'a'.repeat(32);
const sha256 = (bytes) => createHash('sha256').update(bytes).digest('hex');
const ffmpegPath = ['/opt/homebrew/bin/ffmpeg', '/usr/local/bin/ffmpeg'].find(existsSync);

// A movie as far as the service can tell without decoding it: a size, `ftyp`, the QuickTime brand, then filler.
const movie = (fill, length = 200) => Buffer.concat([Buffer.from([0, 0, 0, 0x14]), Buffer.from('ftypqt  '), Buffer.alloc(8), Buffer.alloc(length, fill)]);

// Stand-ins for ffmpeg and ffprobe: the first writes its last argument, the second says every file lasts two minutes.
function fakes(dir, {fail = false} = {}) {
  const ffmpeg = join(dir, 'ffmpeg'), ffprobe = join(dir, 'ffprobe');
  writeFileSync(ffmpeg, fail ? '#!/bin/sh\necho "encoder exploded" >&2\nexit 1\n' : '#!/bin/sh\nfor last; do :; done\nprintf "fake" > "$last"\n');
  writeFileSync(ffprobe, '#!/bin/sh\necho 120.0\n');
  chmodSync(ffmpeg, 0o755); chmodSync(ffprobe, 0o755);
  return {ffmpeg, ffprobe};
}

async function serve(handler, run) {
  const server = http.createServer({requestTimeout: 0}, handler);
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  try { return await run(`http://127.0.0.1:${server.address().port}`); } finally { server.closeAllConnections(); server.close(); }
}

// One ledger, one originals listener (`base`, with video mounted) and one capture listener (`tunnel`, which never mounts it).
async function harness(run, {config = {}, free = async () => 1e12, working = true, idleMs = 60000, lingerMs = 5000, maxAttempts = 3, intake: intakeConfig = {}} = {}) {
  const env = fixture({config: {maxAttempts, ...intakeConfig}});
  const devices = new Devices(env.intake.store.db);
  const logs = [], notices = [];
  const log = (entry) => logs.push(entry);
  const tools = fakes(mkdtempSync(join(tmpdir(), 'video-fakes-')), {fail: !working});
  const sessions = new VideoSessions({db: env.intake.store.db, intake: env.intake, devices, evidenceRoot: join(env.root, 'evidence/video/sessions'),
    derivedRoot: join(env.root, 'generated/video'), spoolDir: join(env.root, 'spool/video'), timeZone: 'America/New_York', maxAttempts, free,
    config: {maxTakeBytes: 5000, minFreeBytes: 1000, warnBytes: 1e12, ...config}, ...tools, notify: async (text) => notices.push(text), log});
  const video = videoHandler(sessions, {devices, signedBase: SIGNED, idleMs, lingerMs, log});
  const originals = audioHandler(env.intake, {devices, privateOrigin: PRIVATE, video, log});
  // Even given the devices and a signed path, the capture listener answers no video route.
  const tunnel = captureHandler(env.intake, {maxBytes: 4096, spoolDir: join(env.root, 'spool'), devices, signedPath: SIGNED, log});
  await serve(tunnel, (capture) => serve(originals, (base) => run({...env, devices, sessions, base, capture, logs, notices, tools,
    pair: (name = 'Test iPhone', model = 'iPhone17,1', {confirm = true} = {}) => pairDevice(devices, name, model, confirm),
    settle: async () => { await sessions.drain(); await env.intake.drain(); await env.intake.idle(); }})));
}

function pairDevice(devices, name, model, confirm) {
  const {publicKey, privateKey} = generateKeyPairSync('ec', {namedCurve: 'P-256'});
  const key = publicKey.export({format: 'der', type: 'spki'}).toString('base64');
  const {ticket} = devices.mint();
  const proof = sign('sha256', Buffer.from(canonicalPairing({ticket, publicKey: key})), privateKey).toString('base64');
  const {deviceId} = devices.pair({ticket, publicKey: key, proof, name, model});
  if (confirm) devices.confirm(deviceId);
  return {id: deviceId, privateKey};
}

// A signed PUT, the way HumanwareKit signs one. `digest` and `signedPath` let a test lie.
function signedHeaders(device, path, body, {contentType, digest = sha256(body), signedPath = SIGNED + path} = {}) {
  const message = canonicalRequest({method: 'PUT', path: signedPath, deviceId: device.id, contentType, digest});
  return {'content-type': contentType, 'x-humanware-device': device.id, 'x-humanware-content-sha256': digest,
    'x-humanware-signature': sign('sha256', Buffer.from(message), device.privateKey).toString('base64')};
}
async function put(base, device, path, body, {contentType = 'video/quicktime', ...lie} = {}) {
  const response = await fetch(`${base}/device/video${path}`, {method: 'PUT', body, headers: signedHeaders(device, path, body, {contentType, ...lie})});
  return {status: response.status, body: await response.json()};
}
const putTake = (base, device, n, bytes, options, sid = SID) => put(base, device, `/${sid}/takes/${n}`, bytes, options);
const putManifest = (base, device, value, options = {}, sid = value.sessionId ?? SID) =>
  put(base, device, `/${sid}`, Buffer.from(JSON.stringify(value)), {contentType: 'application/json', ...options});

// Sends the headers and a first piece of a declared body, then waits: an answer that arrives now was decided without the body.
function partial(base, device, path, bytes, {declared = 4000, sent = 100} = {}) {
  return new Promise((resolve, reject) => {
    const request = http.request(`${base}/device/video${path}`, {method: 'PUT', headers: {...signedHeaders(device, path, bytes, {contentType: 'video/quicktime'}), 'content-length': String(declared)}});
    request.on('response', (response) => {
      const chunks = [];
      response.on('data', (chunk) => chunks.push(chunk));
      response.on('end', () => { request.destroy(); resolve({status: response.statusCode, body: JSON.parse(Buffer.concat(chunks).toString()), connection: response.headers.connection}); });
    });
    request.on('error', (error) => (error.code === 'ECONNRESET' || error.code === 'EPIPE' ? undefined : reject(error)));
    request.write(Buffer.alloc(sent, 0x41));
  });
}

// Sends the headers and then the declared body as fast as the listener takes it, the way a phone sends a multi-gigabyte take, until an
// answer or a transport error. An answer decided from the headers has to arrive while the body is still pouring in.
function flood(base, device, path, bytes, {declared = 512 * 1024 * 1024} = {}) {
  return new Promise((resolve) => {
    const request = http.request(`${base}/device/video${path}`, {method: 'PUT', headers: {...signedHeaders(device, path, bytes, {contentType: 'video/quicktime'}), 'content-length': String(declared)}});
    const piece = Buffer.alloc(1024 * 1024, 0x41);
    let written = 0, settled = false;
    const settle = (value) => { if (!settled) { settled = true; request.destroy(); resolve(value); } };
    const pour = () => { while (!settled && written < declared && request.write(piece)) written += piece.length; };
    request.on('drain', pour);
    request.on('response', (response) => {
      const chunks = [];
      response.on('data', (chunk) => chunks.push(chunk));
      response.on('end', () => settle({status: response.statusCode, body: JSON.parse(Buffer.concat(chunks).toString())}));
      response.on('error', (error) => settle({lost: error.code}));
    });
    // A reset can arrive a moment before an answer that is already on its way up; give the answer that moment.
    request.on('error', (error) => setTimeout(() => settle({lost: error.code}), 200));
    pour();
  });
}

// The same over a bare socket, by a sender that ignores the answer and never stops: it reports the answer's status line and how long
// the listener let it go on.
function deaf(base, device, path, bytes, {declared}) {
  return new Promise((resolve) => {
    const {hostname, port} = new URL(base), began = Date.now();
    const headers = {host: `${hostname}:${port}`, ...signedHeaders(device, path, bytes, {contentType: 'video/quicktime'}), 'content-length': String(declared)};
    const socket = net.connect(Number(port), hostname);
    const piece = Buffer.alloc(1024 * 1024, 0x41);
    let heard = '', answeredAfterMs;
    const pour = () => { while (!socket.destroyed && socket.write(piece)); };
    socket.on('connect', () => { socket.write(`PUT /device/video${path} HTTP/1.1\r\n${Object.entries(headers).map(([name, value]) => `${name}: ${value}\r\n`).join('')}\r\n`); pour(); });
    socket.on('drain', pour);
    socket.on('data', (chunk) => { answeredAfterMs ??= Date.now() - began; heard += chunk; });
    socket.on('error', () => {});
    socket.on('close', () => resolve({statusLine: heard.split('\r\n')[0], answeredAfterMs, closedAfterMs: Date.now() - began}));
  });
}

// The same PUT with no Content-Length (chunked), so only the bytes that arrive can show it is too large.
function chunked(base, device, path, bytes) {
  return new Promise((resolve, reject) => {
    const request = http.request(`${base}/device/video${path}`, {method: 'PUT', headers: {...signedHeaders(device, path, bytes, {contentType: 'video/quicktime'}), 'transfer-encoding': 'chunked'}});
    request.on('response', (response) => {
      const chunks = [];
      response.on('data', (chunk) => chunks.push(chunk));
      response.on('end', () => resolve({status: response.statusCode, body: JSON.parse(Buffer.concat(chunks).toString())}));
    });
    request.on('error', (error) => (error.code === 'ECONNRESET' || error.code === 'EPIPE' ? undefined : reject(error)));
    for (let at = 0; at < bytes.length; at += 400) request.write(bytes.subarray(at, at + 400));
    request.end();
  });
}

const manifestOf = (takes, extra = {}, sid = SID) => ({schema: 'humanware.video-session/1', sessionId: sid, label: 'tennis', startedAt: '2026-12-22T21:02:11.000Z', endedAt: '2026-12-22T22:04:40.000Z',
  client: 'ios/0.2.25 (202612230130)', location: {latitude: 40.678178, longitude: -73.944158, city: 'Brooklyn', state: 'NY', name: '123 Example St'},
  settings: {width: 1920, height: 1080, fps: 60, codec: 'hevc', videoBitRate: 6000000, audio: true, lens: 'wide'},
  takes: takes.map((bytes, at) => ({index: at + 1, bytes: bytes.length, sha256: sha256(bytes), startedAt: new Date(Date.parse('2026-12-22T21:02:11.000Z') + at * 1_800_000).toISOString(),
    durationSeconds: 1500, endedBy: 'stop'})), ...extra});

const files = (dir) => existsSync(dir) ? readdirSync(dir, {withFileTypes: true}).flatMap(e => (e.isDirectory() ? files(join(dir, e.name)) : [join(dir, e.name)])) : [];
const mode = (path) => statSync(path).mode & 0o777;
const TAKE = movie(1);

test('a signed take is spooled, hashed and stored create-only with mode 0600, then filed under the session\'s month in the instance time zone', async () => {
  await harness(async ({base, pair, sessions, root, settle}) => {
    const device = pair();
    const stored = await putTake(base, device, 1, TAKE);
    assert.deepEqual([stored.status, stored.body], [201, {status: 'stored', bytes: TAKE.length, sha256: sha256(TAKE)}]);
    const take = sessions.take(SID, 1);
    assert.equal(mode(take.path), 0o600);
    assert.deepEqual(readFileSync(take.path), TAKE);
    assert.deepEqual(files(join(root, 'spool/video')), [], 'nothing stays in the spool');
    const done = await putManifest(base, device, manifestOf([TAKE]));
    assert.deepEqual([done.status, done.body], [200, {status: 'complete'}]);
    const filed = join(root, 'evidence/video/sessions/2026/12', SID);
    assert.deepEqual(readdirSync(filed).sort(), ['session.json', 'take-1.mov']);
    assert.deepEqual([mode(join(filed, 'take-1.mov')), mode(join(filed, 'session.json'))], [0o600, 0o600]);
    assert.deepEqual(readFileSync(join(filed, 'take-1.mov')), TAKE, 'byte for byte');
    assert(!existsSync(take.path), 'the staged copy is gone once filed');
    const record = JSON.parse(readFileSync(join(filed, 'session.json')));
    assert.deepEqual([record.device.name, record.device.model, record.label], ['Test iPhone', 'iPhone17,1', 'tennis']);
    await settle();
  });
});

test('the month is the session\'s startedAt in the instance time zone, not the day it arrived', async () => {
  await harness(async ({base, pair, root}) => {
    const device = pair();
    await putTake(base, device, 1, TAKE);
    // 03:30 UTC on 1 January is still 31 December in New York.
    await putManifest(base, device, manifestOf([TAKE], {startedAt: '2027-01-01T03:30:00.000Z', endedAt: '2027-01-01T04:30:00.000Z'}));
    assert(existsSync(join(root, 'evidence/video/sessions/2026/12', SID, 'take-1.mov')));
  });
});

test('a take already stored with the same digest is answered 200 from the headers, without reading the body, and the connection closes', async () => {
  await harness(async ({base, pair, sessions, root}) => {
    const device = pair();
    await putTake(base, device, 1, TAKE);
    const again = await partial(base, device, `/${SID}/takes/1`, TAKE);
    assert.deepEqual([again.status, again.body.status, again.connection], [200, 'duplicate', 'close']);
    const whole = await putTake(base, device, 1, TAKE);
    assert.deepEqual([whole.status, whole.body.status], [200, 'duplicate']);
    assert.equal(sessions.stored(SID).length, 1);
    assert.deepEqual(files(join(root, 'spool/video')), []);
  });
});

test('an answer decided from the headers reaches the device every time, though a very large body is still arriving', async () => {
  await harness(async ({base, pair}) => {
    const device = pair();
    const stranger = {id: 'b'.repeat(32), privateKey: generateKeyPairSync('ec', {namedCurve: 'P-256'}).privateKey};
    await putTake(base, device, 1, TAKE);
    const answers = [];
    for (let n = 0; n < 25; n++) {
      const again = await flood(base, device, `/${SID}/takes/1`, TAKE);
      const refused = await flood(base, stranger, `/${'c'.repeat(32)}/takes/1`, TAKE);
      answers.push([again.status ?? again.lost, again.body?.status, refused.status ?? refused.lost, refused.body?.error]);
    }
    assert.deepEqual(answers, Array(25).fill([200, 'duplicate', 401, 'unknown_device']));
  }, {config: {maxTakeBytes: 1024 * 1024 * 1024}});
});

test('a sender that ignores an early answer and never stops is cut off after the linger, not held open', async () => {
  await harness(async ({base}) => {
    const stranger = {id: 'b'.repeat(32), privateKey: generateKeyPairSync('ec', {namedCurve: 'P-256'}).privateKey};
    const refused = await deaf(base, stranger, `/${SID}/takes/1`, TAKE, {declared: 64 * 1024 * 1024 * 1024});
    assert.equal(refused.statusLine, 'HTTP/1.1 401 Unauthorized');
    assert.ok(refused.answeredAfterMs < 300, `answered after ${refused.answeredAfterMs} ms, before the linger ran out`);
    assert.ok(refused.closedAfterMs >= 300 && refused.closedAfterMs < 3000, `closed after ${refused.closedAfterMs} ms`);
  }, {lingerMs: 300, config: {maxTakeBytes: 128 * 1024 * 1024 * 1024}});
});

test('a take that exists with a different digest is a conflict, and the stored file is untouched', async () => {
  await harness(async ({base, pair, sessions}) => {
    const device = pair();
    await putTake(base, device, 1, TAKE);
    const other = movie(9);
    const conflict = await putTake(base, device, 1, other);
    assert.deepEqual([conflict.status, conflict.body.error], [409, 'take_conflict']);
    assert.deepEqual(readFileSync(sessions.take(SID, 1).path), TAKE);
  });
});

test('create-only: bytes already on disk where a take would go, with no ledger row, are never overwritten', async () => {
  await harness(async ({base, pair, sessions, root}) => {
    const device = pair();
    const staged = join(root, 'evidence/video/sessions/.incoming', SID, 'take-1.mov');
    mkdirSync(join(staged, '..'), {recursive: true});
    writeFileSync(staged, movie(7));
    const refused = await putTake(base, device, 1, TAKE);
    assert.deepEqual([refused.status, refused.body.error], [409, 'take_conflict']);
    assert.deepEqual(readFileSync(staged), movie(7), 'not overwritten');
    assert.equal(sessions.take(SID, 1), undefined);
    // The same bytes left by a crash before the ledger row are found and kept.
    const kept = await putTake(base, device, 2, TAKE);
    assert.equal(kept.status, 201);
  });
});

test('a body that is not the signed digest is body_mismatch and nothing is kept', async () => {
  await harness(async ({base, pair, sessions, root}) => {
    const device = pair();
    const answer = await putTake(base, device, 1, movie(2), {digest: sha256(TAKE)});
    assert.deepEqual([answer.status, answer.body.error], [400, 'body_mismatch']);
    assert.equal(sessions.session(SID), undefined);
    assert.deepEqual(files(join(root, 'spool/video')), []);
    assert.deepEqual(files(join(root, 'evidence')), []);
  });
});

test('only a QuickTime or MP4 movie is accepted, read from the bytes and never from the client\'s type', async () => {
  await harness(async ({base, pair, sessions}) => {
    const device = pair();
    const jpeg = Buffer.concat([Buffer.from([0xff, 0xd8, 0xff, 0xe0]), Buffer.alloc(200, 1)]);
    const heic = Buffer.concat([Buffer.from([0, 0, 0, 0x18]), Buffer.from('ftypheic'), Buffer.alloc(200)]);
    const m4a = Buffer.concat([Buffer.from([0, 0, 0, 0x18]), Buffer.from('ftypM4A '), Buffer.alloc(200)]);
    for (const body of [jpeg, heic, m4a, Buffer.from('short'), Buffer.alloc(0)]) {
      const answer = await putTake(base, device, 1, body);
      assert.deepEqual([answer.status, answer.body.error], [415, 'unsupported_video']);
    }
    assert.equal(sessions.session(SID), undefined);
    const mp4 = Buffer.concat([Buffer.from([0, 0, 0, 0x18]), Buffer.from('ftypisom'), Buffer.alloc(200)]);
    assert.equal((await putTake(base, device, 1, mp4, {contentType: 'text/plain'})).status, 201, 'the bytes decide, not the declared type');
    assert.equal(sessions.take(SID, 1).media_type, 'video/mp4');
    assert.deepEqual([movieType(movie(0)).mediaType, movieType(Buffer.alloc(4))], ['video/quicktime', null]);
  });
});

test('too large is refused by the declared length before any body, and by the bytes that actually arrive', async () => {
  await harness(async ({base, pair, sessions, root, logs}) => {
    const device = pair();
    const declared = await partial(base, device, `/${SID}/takes/1`, TAKE, {declared: 6000});
    assert.deepEqual([declared.status, declared.body.error, declared.connection], [413, 'oversized', 'close']);
    const big = movie(3, 6000);
    const streamed = await chunked(base, device, `/${SID}/takes/1`, big);
    assert.deepEqual([streamed.status, streamed.body.error], [413, 'oversized']);
    assert.equal(sessions.session(SID), undefined);
    assert.deepEqual(files(join(root, 'spool/video')), []);
    assert(logs.some(entry => entry.event === 'video_rejected' && entry.reason === 'oversized'));
  });
});

test('an unpaired, an unconfirmed, a revoked device and a signature for another path are all refused before the body is read', async () => {
  await harness(async ({base, pair, devices, sessions, root}) => {
    const stranger = {id: 'b'.repeat(32), privateKey: generateKeyPairSync('ec', {namedCurve: 'P-256'}).privateKey};
    const unconfirmed = pair('Pending', 'iPhone', {confirm: false});
    const revoked = pair('Gone', 'iPhone');
    devices.revoke(revoked.id);
    const live = pair();
    for (const [device, reason] of [[stranger, 'unknown_device'], [unconfirmed, 'unknown_device'], [revoked, 'revoked_device']]) {
      const answer = await partial(base, device, `/${SID}/takes/1`, TAKE);
      assert.deepEqual([answer.status, answer.body.error, answer.connection], [401, reason, 'close']);
    }
    const wrongPath = await putTake(base, live, 1, TAKE, {signedPath: `${SIGNED}/${SID}/takes/2`});
    assert.deepEqual([wrongPath.status, wrongPath.body.error], [401, 'bad_signature']);
    const asCapture = await putTake(base, live, 1, TAKE, {signedPath: '/voice-intake/device/capture'});
    assert.equal(asCapture.status, 401, 'a capture signature is not a video signature');
    assert.equal(sessions.session(SID), undefined);
    assert.deepEqual(files(join(root, 'spool/video')), []);
    assert.deepEqual(files(join(root, 'evidence')), []);
  });
});

test('a device cannot add to another device\'s session', async () => {
  await harness(async ({base, pair}) => {
    const first = pair('One', 'iPhone'), second = pair('Two', 'iPhone');
    await putTake(base, first, 1, TAKE);
    const taken = await putTake(base, second, 2, movie(4));
    assert.deepEqual([taken.status, taken.body.error], [409, 'session_conflict']);
    assert.equal((await putManifest(base, second, manifestOf([TAKE]))).status, 409);
  });
});

test('the free-space floor refuses a take that would leave the volume under it, with 507, before anything is stored', async () => {
  await harness(async ({base, pair, sessions, root}) => {
    const device = pair();
    const refused = await putTake(base, device, 1, movie(1, 700));
    assert.deepEqual([refused.status, refused.body.error], [507, 'insufficient_storage']);
    assert.equal(sessions.session(SID), undefined);
    assert.deepEqual(files(join(root, 'spool/video')), []);
    assert.equal((await putTake(base, device, 1, movie(1, 100))).status, 201, 'a small one still fits above the floor');
  }, {free: async () => 1500});
});

test('a manifest before the takes is accepted and lists what is missing; the session completes when the last take and the manifest are in', async () => {
  await harness(async ({base, pair, sessions}) => {
    const device = pair();
    const second = movie(2);
    const manifest = manifestOf([TAKE, second]);
    const early = await putManifest(base, device, manifest);
    assert.deepEqual([early.status, early.body], [202, {status: 'accepted', missingTakes: [1, 2]}]);
    await putTake(base, device, 1, TAKE);
    const one = await putManifest(base, device, manifest);
    assert.deepEqual([one.status, one.body], [202, {status: 'accepted', missingTakes: [2]}], 'missing takes are listed');
    await putTake(base, device, 2, second);
    const done = await putManifest(base, device, manifest);
    assert.deepEqual([done.status, done.body], [200, {status: 'complete'}]);
    assert.equal(sessions.session(SID).state, 'complete');
  });
});

test('a later manifest replaces an earlier one until the session is complete; after that a different one is refused and the same one answers the same', async () => {
  await harness(async ({base, pair, sessions}) => {
    const device = pair();
    await putTake(base, device, 1, TAKE);
    const first = manifestOf([TAKE, movie(2)], {note: 'first thoughts'});
    assert.equal((await putManifest(base, device, first)).status, 202);
    const second = manifestOf([TAKE], {note: 'second thoughts'});
    assert.deepEqual((await putManifest(base, device, second)).body, {status: 'complete'});
    assert.equal(JSON.parse(sessions.session(SID).manifest).note, 'second thoughts');
    const again = await putManifest(base, device, second);
    assert.deepEqual([again.status, again.body], [200, {status: 'complete'}]);
    const different = await putManifest(base, device, manifestOf([TAKE], {note: 'changed my mind'}));
    assert.deepEqual([different.status, different.body], [409, {error: 'session_complete'}]);
    assert.equal(JSON.parse(sessions.session(SID).manifest).note, 'second thoughts');
    const late = await putTake(base, device, 2, movie(2));
    assert.deepEqual([late.status, late.body.error], [409, 'session_complete']);
  });
});

test('a stored take whose bytes or digest differ from the manifest is take_mismatch and the manifest is not kept', async () => {
  await harness(async ({base, pair, sessions}) => {
    const device = pair();
    await putTake(base, device, 1, TAKE);
    const wrong = manifestOf([movie(5)]);
    const answer = await putManifest(base, device, wrong);
    assert.deepEqual([answer.status, answer.body], [409, {error: 'take_mismatch', takes: [1]}]);
    assert.equal(sessions.session(SID).manifest, null);
    assert.equal(sessions.session(SID).state, 'receiving');
  });
});

test('a malformed manifest is refused with a reason; the label is optional but must be well formed when present', async () => {
  const good = manifestOf([TAKE]);
  assert.equal(parseManifest(good, SID).label, 'tennis');
  const {label, ...unlabelled} = good;
  assert.equal(parseManifest(unlabelled, SID).label, null, 'no label key is accepted');
  assert.equal(parseManifest({...good, label: null}, SID).label, null);
  const bad = (change, reason) => assert.throws(() => parseManifest({...good, ...change}, SID), {status: 400, reason});
  bad({label: 'Tennis Match'}, 'label'); bad({label: ''}, 'label'); bad({label: 5}, 'label');
  bad({schema: 'other/1'}, 'schema'); bad({sessionId: 'c'.repeat(32)}, 'sessionId'); bad({note: 'x'.repeat(20_001)}, 'note');
  bad({startedAt: 'yesterday'}, 'startedAt'); bad({endedAt: '2026-12-22T20:00:00.000Z'}, 'endedAt'); bad({takes: []}, 'takes');
  bad({takes: [{...good.takes[0], endedBy: 'sunset'}]}, 'takes.endedBy'); bad({takes: [good.takes[0], good.takes[0]]}, 'takes.index');
  bad({takes: [{...good.takes[0], sha256: 'abc'}]}, 'takes.sha256'); bad({location: {latitude: 95, longitude: 0}}, 'location');
  assert.equal(parseManifest({...good, note: '   '}, SID).note, null);
  await harness(async ({base, pair}) => {
    const device = pair();
    const answer = await putManifest(base, device, {...good, label: 'Not Valid'});
    assert.deepEqual([answer.status, answer.body.error, answer.body.reason], [400, 'invalid_manifest', 'label']);
    const text = await put(base, device, `/${SID}`, Buffer.from('{}'), {contentType: 'text/plain'});
    assert.deepEqual([text.status, text.body.error], [415, 'json_required']);
    const broken = await put(base, device, `/${SID}`, Buffer.from('{nope'), {contentType: 'application/json'});
    assert.deepEqual([broken.status, broken.body.reason], [400, 'json']);
    const huge = await put(base, device, `/${SID}`, Buffer.alloc(300 * 1024, 0x20), {contentType: 'application/json'});
    assert.deepEqual([huge.status, huge.body.error], [413, 'oversized']);
  });
});

test('the capture listener, the only tunnel target, answers 404 to every video route even with a valid signature', async () => {
  await harness(async ({capture, pair}) => {
    const device = pair();
    for (const path of [`/${SID}/takes/1`, `/${SID}`]) {
      const response = await fetch(`${capture}/device/video${path}`, {method: 'PUT', body: TAKE, headers: signedHeaders(device, path, TAKE, {contentType: 'video/quicktime'})});
      assert.deepEqual([response.status, (await response.json()).error], [404, 'not_found']);
    }
    for (const path of [`/video/${SID}/`, `/video/${SID}/timelapse.mp4`, `/video/${SID}/poster.jpg`, `/video/${SID}/take/1`]) {
      assert.equal((await fetch(`${capture}${path}`)).status, 404);
    }
  });
});

test('a finished session is derived outside the capture worker, then posted as one thread; a note admits one agent turn and none admits none', async () => {
  await harness(async ({base, pair, intake, posts, calls, sessions, settle, root}) => {
    const device = pair();
    const second = movie(2);
    const manifest = manifestOf([TAKE, second], {note: 'Serve felt better. Book the court for Thursday.'});
    manifest.takes[0].endedBy = 'thermal';
    manifest.takes[1].startedAt = '2026-12-22T21:31:11.000Z';
    await putTake(base, device, 1, TAKE); await putTake(base, device, 2, second);
    assert.equal((await putManifest(base, device, manifest)).status, 200);
    // The row is not in the capture ledger until the time lapse exists.
    await sessions.idle();
    assert.equal(sessions.session(SID).state, 'complete');
    await settle();
    assert(existsSync(join(root, 'generated/video', SID, 'timelapse.mp4')) && existsSync(join(root, 'generated/video', SID, 'poster.jpg')));
    assert.equal(posts.length, 2);
    assert.deepEqual([posts[0].part, posts[0].text], ['root', 'Tennis · 1 h 2 min']);
    const reply = posts[1].text;
    assert.deepEqual([posts[1].part, posts[1].threadTs], ['transcript', '1793.1']);
    const lines = reply.split('\n').filter(Boolean);
    assert.equal(lines[0], '📱 · Brooklyn, NY');
    assert.equal(lines[1], 'Serve felt better. Book the court for Thursday.');
    assert.equal(lines[2], `<${PRIVATE}/voice-intake/video/${SID}/|▶ Time lapse and full session>`);
    assert.match(lines[3], /^\d+ kB · 2 takes$/);
    assert.equal(lines[4], 'Gap of 4 min between take 1 and take 2 (the phone got too hot).');
    assert.equal(lines[5], REPLY_RULE);
    assert(!/40\.6|73\.9|123 Example/.test(reply), 'coordinates and the street never reach Slack');
    const row = intake.store.get(SID);
    assert.deepEqual([row.kind, row.state, row.device_name, row.device_id, row.client], ['video', 'dispatched', 'Test iPhone', device.id, 'ios/0.2.25 (202612230130)']);
    assert.equal(calls.length, 1, 'a note admits one agent turn');
    assert.equal(calls[0][0], 'agent');
    const request = JSON.parse(readFileSync(join(intake.requestsDir, SID, 'request.json')));
    assert.deepEqual([request.kind, request.transcript, request.itemUrl], ['video', 'Serve felt better. Book the court for Thursday.', `${PRIVATE}/voice-intake/video/${SID}/`]);
    assert.equal(request.video.footageSupplied, false);
    assert.match(request.video.footageNote, /must not be sent to any model or service/);
    assert.equal(request.video.takes.length, 2);
    assert.match(calls[0][1].message, /footage was not supplied to this turn and must not be sent to any model or service/);
    assert(!/speech recognition/.test(calls[0][1].message), 'typed words, not a recognised voice');
    await settle();
    assert.equal(posts.length, 2, 'a second pass posts nothing more');
  });
  await harness(async ({base, pair, posts, calls, intake, settle}) => {
    const device = pair();
    await putTake(base, device, 1, TAKE);
    assert.equal((await putManifest(base, device, manifestOf([TAKE]))).status, 200);
    await settle();
    assert.equal(posts.length, 2, 'posted');
    assert.deepEqual(calls, [], 'a session with no note admits no turn');
    assert.equal(intake.store.get(SID).state, 'dispatched');
    assert(!posts[1].text.includes('Gap'));
    assert.match(posts[1].text, /1 take\n/);
  });
});

test('a session without a label is posted as "Video session · 1 h 2 min" and its page shows no label', async () => {
  await harness(async ({base, pair, posts, settle}) => {
    const device = pair();
    await putTake(base, device, 1, TAKE);
    const {label, ...unlabelled} = manifestOf([TAKE]);
    assert.equal((await putManifest(base, device, unlabelled)).status, 200);
    await settle();
    assert.equal(posts[0].text, 'Video session · 1 h 2 min');
    const page = await (await fetch(`${base}/video/${SID}/`)).text();
    assert.match(page, /<h1>Video session · 1 h 2 min<\/h1>/);
    assert(!/tennis/i.test(page));
  });
  assert.equal(formatDuration(45), '1 min');
  assert.deepEqual([formatDuration(3749), formatDuration(7200), formatDuration(2700)], ['1 h 2 min', '2 h', '45 min']);
});

test('a derive failure is retried, then held, and health fails; a held session posts nothing', async () => {
  await harness(async ({base, pair, sessions, intake, posts, logs, settle}) => {
    const device = pair();
    await putTake(base, device, 1, TAKE);
    await putManifest(base, device, manifestOf([TAKE]));
    await sessions.idle();
    assert.deepEqual([sessions.session(SID).state, sessions.session(SID).attempts], ['complete', 1], 'the first pass failed and the session is still to be tried');
    assert.equal((await fetch(`${base}/health`)).status, 200);
    await settle();
    assert.equal(sessions.session(SID).attempts, 2, 'retried on the next pass');
    await settle();
    const held = sessions.session(SID);
    assert.deepEqual([held.state, held.reason, held.attempts], ['held', 'derive_failed', 3]);
    assert.deepEqual(intake.store.health(), {sqlite: true, open: 0, held: 1});
    const health = await fetch(`${base}/health`);
    assert.equal(health.status, 503);
    assert.equal((await health.json()).held, 1);
    assert.equal(intake.store.get(SID), undefined, 'never reached the capture ledger');
    assert.deepEqual(posts, []);
    const failures = logs.filter(entry => entry.event === 'video_derive_failed');
    assert.deepEqual([failures.length, failures[0].step, failures[0].detail], [3, 'derive', 'encoder exploded']);
  }, {working: false});
  // A pass that fails once and then works posts the session, and the failed attempt is not repeated work.
  await harness(async ({base, pair, sessions, posts, settle}) => {
    const device = pair();
    await putTake(base, device, 1, TAKE);
    await putManifest(base, device, manifestOf([TAKE]));
    await sessions.idle();
    assert.equal(sessions.session(SID).attempts, 1);
    sessions.ffmpeg = fakes(mkdtempSync(join(tmpdir(), 'video-fakes-'))).ffmpeg;
    await settle();
    assert.equal(posts.length, 2);
    assert.equal(sessions.session(SID).state, 'complete');
  }, {working: false});
});

test('the read-back serves the time lapse, poster and each take with byte ranges, and a small page with a strict policy', async () => {
  await harness(async ({base, pair, settle}) => {
    const device = pair();
    const second = movie(2, 300);
    await putTake(base, device, 1, TAKE); await putTake(base, device, 2, second);
    await putManifest(base, device, manifestOf([TAKE, second], {note: '<script>alert(1)</script> & more'}));
    await settle();
    const page = await fetch(`${base}/video/${SID}/`);
    const html = await page.text();
    assert.equal(page.status, 200);
    assert.match(page.headers.get('content-type'), /^text\/html/);
    const policy = page.headers.get('content-security-policy');
    assert.match(policy, /default-src 'none'/);
    assert.match(policy, /style-src 'sha256-[A-Za-z0-9+/=]+'/);
    assert(!/script-src|unsafe-/.test(policy));
    assert.match(html, /color-scheme/);
    assert.match(html, /<video controls preload="metadata" poster="poster.jpg" src="timelapse.mp4">/);
    assert.match(html, /src="take\/1"/); assert.match(html, /src="take\/2"/);
    assert(!html.includes('<script>'), 'the note is text, never markup');
    assert.match(html, /&lt;script&gt;alert\(1\)&lt;\/script&gt; &amp; more/);
    assert.equal(page.headers.get('x-content-type-options'), 'nosniff');
    assert.equal((await fetch(`${base}/video/${SID}`, {redirect: 'manual'})).status, 308);

    const whole = await fetch(`${base}/video/${SID}/take/1`);
    assert.deepEqual([whole.status, whole.headers.get('content-type'), whole.headers.get('accept-ranges'), Number(whole.headers.get('content-length'))], [200, 'video/quicktime', 'bytes', TAKE.length]);
    assert.deepEqual(Buffer.from(await whole.arrayBuffer()), TAKE);
    const slice = await fetch(`${base}/video/${SID}/take/2`, {headers: {range: 'bytes=20-29'}});
    assert.deepEqual([slice.status, slice.headers.get('content-range'), slice.headers.get('content-length')], [206, `bytes 20-29/${second.length}`, '10']);
    assert.deepEqual(Buffer.from(await slice.arrayBuffer()), second.subarray(20, 30));
    const tail = await fetch(`${base}/video/${SID}/take/1`, {headers: {range: 'bytes=-4'}});
    assert.deepEqual([tail.status, Buffer.from(await tail.arrayBuffer())], [206, TAKE.subarray(-4)]);
    const beyond = await fetch(`${base}/video/${SID}/take/1`, {headers: {range: `bytes=${TAKE.length}-`}});
    assert.deepEqual([beyond.status, beyond.headers.get('content-range')], [416, `bytes */${TAKE.length}`]);
    const lapse = await fetch(`${base}/video/${SID}/timelapse.mp4`, {headers: {range: 'bytes=1-2'}});
    assert.deepEqual([lapse.status, lapse.headers.get('content-type'), await lapse.text()], [206, 'video/mp4', 'ak']);
    const poster = await fetch(`${base}/video/${SID}/poster.jpg`);
    assert.deepEqual([poster.status, poster.headers.get('content-type')], [200, 'image/jpeg']);
    for (const path of [`/video/${SID}/take/3`, `/video/${'c'.repeat(32)}/`, `/video/${SID}/other.mp4`, `/video/${SID}/take/0`]) assert.equal((await fetch(`${base}${path}`)).status, 404, path);
  });
});

test('nothing is served for a session that is not complete', async () => {
  await harness(async ({base, pair}) => {
    const device = pair();
    await putTake(base, device, 1, TAKE);
    for (const path of ['/', '/take/1', '/timelapse.mp4']) assert.equal((await fetch(`${base}/video/${SID}${path}`)).status, 404);
  });
});

test('a stalled upload is cut after the idle limit, with no whole-request limit, and its spool file is removed', async () => {
  await harness(async ({base, pair, logs, root}) => {
    const device = pair();
    await new Promise((resolve) => {
      const request = http.request(`${base}/device/video/${SID}/takes/1`, {method: 'PUT', headers: {...signedHeaders(device, `/${SID}/takes/1`, TAKE, {contentType: 'video/quicktime'}), 'content-length': '5000'}});
      request.on('error', () => {});
      request.on('close', resolve);
      request.write(TAKE);
    });
    await new Promise(resolve => setTimeout(resolve, 100));
    assert(logs.some(entry => entry.event === 'video_rejected' && entry.reason === 'idle_timeout'));
    assert.deepEqual(files(join(root, 'spool/video')), []);
  }, {idleMs: 150});
});

test('one notice is posted when stored sessions pass the warning level', async () => {
  await harness(async ({base, pair, notices}) => {
    const device = pair();
    await putTake(base, device, 1, movie(1, 100));
    assert.deepEqual(notices, []);
    await putTake(base, device, 2, movie(2, 300));
    await putTake(base, device, 3, movie(3, 100));
    assert.equal(notices.length, 1);
    assert.match(notices[0], /Video sessions on the mini now take/);
  }, {config: {warnBytes: 400}});
});

test('the time lapse runs about a minute and never less than eight times faster', () => {
  assert.equal(speedFor(30), 8);
  assert.equal(speedFor(480), 8);
  assert.equal(speedFor(3600), 60);
});

test('with real ffmpeg, two takes become one time lapse and a poster', {skip: ffmpegPath ? false : 'ffmpeg is not installed'}, async () => {
  const dir = mkdtempSync(join(tmpdir(), 'video-real-'));
  const make = (name, frequency) => {
    const path = join(dir, name);
    execFileSync(ffmpegPath, ['-nostdin', '-loglevel', 'error', '-f', 'lavfi', '-i', 'testsrc=duration=2:size=320x240:rate=30', '-f', 'lavfi', '-i', `sine=frequency=${frequency}:duration=2`,
      '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-c:a', 'aac', '-shortest', '-f', 'mov', path]);
    return readFileSync(path);
  };
  const one = make('one.mov', 440), two = make('two.mov', 660);
  assert.equal(movieType(one.subarray(0, 12)).mediaType, 'video/quicktime', 'ffmpeg\'s own movie passes the byte check');
  await harness(async ({base, pair, sessions, settle, root}) => {
    sessions.ffmpeg = ffmpegPath;
    sessions.ffprobe = join(ffmpegPath, '../ffprobe');
    const device = pair();
    await putTake(base, device, 1, one); await putTake(base, device, 2, two);
    assert.equal((await putManifest(base, device, manifestOf([one, two]))).status, 200);
    await settle();
    assert.equal(sessions.session(SID).attempts, 0);
    const lapse = join(root, 'generated/video', SID, 'timelapse.mp4'), poster = join(root, 'generated/video', SID, 'poster.jpg');
    const probe = (path, entry) => execFileSync(sessions.ffprobe, ['-v', 'error', '-show_entries', entry, '-of', 'csv=p=0', path]).toString().trim();
    const seconds = Number(probe(lapse, 'format=duration'));
    assert(seconds > 0.3 && seconds < 1.5, `two 2-second takes at 8 times ${seconds}`);
    assert.equal(probe(lapse, 'stream=codec_name').split('\n')[0], 'h264');
    assert.equal(probe(lapse, 'stream=codec_type'), 'video', 'no sound');
    const [width, height] = probe(lapse, 'stream=width,height').split(',').map(Number);
    assert.equal(Math.max(width, height), 1280, 'scaled so the long side is 720p\'s 1280');
    assert.equal(width / height, 4 / 3, 'aspect kept');
    assert.deepEqual(readFileSync(poster).subarray(0, 3), Buffer.from([0xff, 0xd8, 0xff]));
    assert.deepEqual([mode(lapse), mode(poster)], [0o600, 0o600]);
    assert.deepEqual(readdirSync(join(root, 'generated/video', SID)).sort(), ['poster.jpg', 'timelapse.mp4'], 'no work files left');
    const served = await fetch(`${base}/video/${SID}/timelapse.mp4`, {headers: {range: 'bytes=0-7'}});
    assert.equal(served.status, 206);
  }, {config: {encoder: 'libx264', hwaccel: '', maxTakeBytes: 1e9}});
});
