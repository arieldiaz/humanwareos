import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import {cpSync, existsSync, mkdtempSync, readdirSync, rmSync, writeFileSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {audioHandler, captureHandler, clearSpool, devicesHandler, parseForm} from './server.mjs';
import {M4A, captureForm, fixture} from './fixture.mjs';

async function serve(handler, run) {
  const server = http.createServer(handler);
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  try { return await run(`http://127.0.0.1:${server.address().port}`); } finally { server.close(); }
}

test('capture listener accepts multipart once, reports duplicates, and rejects everything else', async () => {
  const {intake} = fixture();
  await serve(captureHandler(intake, {maxBytes: 4096, log: () => {}}), async (base) => {
    const first = await fetch(`${base}/capture`, {method: 'POST', body: captureForm()});
    assert.equal(first.status, 202);
    const body = await first.json();
    assert.deepEqual([body.status, body.message], ['accepted', 'Sent ✓ · v5']);
    assert.equal(first.headers.get('cache-control'), 'no-store');
    const again = await fetch(`${base}/capture`, {method: 'POST', body: captureForm()});
    assert.deepEqual([again.status, (await again.json()).message], [200, 'Already sent ✓ · v5']);
    const old = await fetch(`${base}/capture`, {method: 'POST', body: captureForm({capturedAt: '2026-11-06T11:05:00-05:00', shortcutVersion: '3'})});
    assert.deepEqual([old.status, (await old.json()).message], [202, 'Sent ✓ · shortcut v3 is outdated, v5 is available'], 'an old shortcut still uploads and learns a newer build exists');
    const unversioned = await fetch(`${base}/capture`, {method: 'POST', body: captureForm({capturedAt: '2026-11-06T11:06:00-05:00', shortcutVersion: null})});
    assert.deepEqual([unversioned.status, (await unversioned.json()).message], [202, 'Sent ✓ · shortcut pre-v4 is outdated, v5 is available']);
    assert.equal((await fetch(`${base}/capture`, {method: 'POST', body: '{}', headers: {'content-type': 'application/json'}})).status, 415);
    assert.equal((await fetch(`${base}/capture`, {method: 'POST', body: captureForm({audio: Buffer.from('plain text pretending')})})).status, 415);
    assert.equal((await fetch(`${base}/capture`, {method: 'POST', body: captureForm({audio: Buffer.alloc(80 * 1024, 1)})})).status, 413);
    assert.equal((await fetch(`${base}/audio/${body.captureId}`)).status, 404, 'audio is never served on the capture listener');
    assert.equal((await fetch(`${base}/capture`)).status, 404);
    await intake.serial;
  });
});

test('audio listener serves stored audio by id with byte ranges, and nothing else', async () => {
  const {intake} = fixture();
  const {captureId} = await intake.accept(captureForm());
  const dictated = await intake.accept(captureForm({audio: null, text: 'hello'}));
  await serve(audioHandler(intake), async (base) => {
    const full = await fetch(`${base}/audio/${captureId}`);
    assert.equal(full.status, 200);
    assert.equal(full.headers.get('content-type'), 'audio/mp4');
    assert.equal(full.headers.get('referrer-policy'), 'no-referrer');
    assert.equal((await full.arrayBuffer()).byteLength, 76);
    const part = await fetch(`${base}/audio/${captureId}`, {headers: {range: 'bytes=4-11'}});
    assert.equal(part.status, 206);
    assert.equal(part.headers.get('content-range'), 'bytes 4-11/76');
    assert.equal(Buffer.from(await part.arrayBuffer()).toString('latin1'), 'ftypM4A ');
    assert.equal((await fetch(`${base}/audio/${captureId}`, {headers: {range: 'bytes=100-'}})).status, 416);
    assert.equal((await fetch(`${base}/audio/${dictated.captureId}`)).status, 404);
    assert.equal((await fetch(`${base}/audio/../../etc/passwd`)).status, 404);
    assert.equal((await fetch(`${base}/capture`, {method: 'POST', body: captureForm()})).status, 404, 'capture is never accepted on the audio listener');
  });
});

// The framing Shortcuts' HTTP layer (JXHTTPMultipartBody in ActionKit) writes:
// `multipart/form-data; charset=utf-8; boundary=JXHTTP-<guid>-<time>`, a
// text/plain part per field, and a file part with the file's own name and type.
const BOUNDARY = 'JXHTTP-6B0D1D3E-4C5A-4F7B-9E21-0A1B2C3D4E5F-12345-00001A2B3C4D5E6F-1793650000';
function shortcutsBody({eol = '\r\n', close = true, filename = 'filename="Recording 6 Nov 2026 at 11.03 AM.m4a"', audio = M4A} = {}) {
  const part = (name, body, headers) => Buffer.concat([Buffer.from(`--${BOUNDARY}${eol}Content-Disposition: form-data; name="${name}"${headers}${eol}${eol}`), Buffer.from(body), Buffer.from(eol)]);
  const text = `${eol}Content-Type: text/plain; charset=utf-8`;
  return Buffer.concat([part('audio', audio, `; ${filename}${eol}Content-Type: audio/x-m4a`), part('deviceName', 'Ariel’s MacBook Pro', text),
    part('deviceModel', 'MacBook Pro', text), part('capturedAt', '2026-11-06T11:03:12-05:00', text), part('shortcutVersion', '5', text), Buffer.from(close ? `--${BOUNDARY}--${eol}` : '')]);
}
const SHORTCUTS_TYPE = `multipart/form-data; charset=utf-8; boundary=${BOUNDARY}`;

test('form parser reads Shortcuts multipart and tolerates framing variants', async () => {
  const variants = [
    [shortcutsBody(), SHORTCUTS_TYPE],
    [shortcutsBody(), `Multipart/Form-Data; boundary="${BOUNDARY}"`],
    [shortcutsBody({eol: '\n'}), SHORTCUTS_TYPE],
    [shortcutsBody({close: false}), SHORTCUTS_TYPE],
    [shortcutsBody({filename: "filename*=UTF-8''Ariel%E2%80%99s%20memo.m4a"}), SHORTCUTS_TYPE],
    [shortcutsBody(), 'application/octet-stream'],
    [shortcutsBody(), 'multipart/form-data'],
  ];
  for (const [body, type] of variants) {
    const form = parseForm(body, type);
    const audio = form.get('audio');
    assert.ok(audio instanceof File, type);
    assert.deepEqual(Buffer.from(await audio.arrayBuffer()), M4A, type);
    assert.deepEqual([form.get('deviceName'), form.get('deviceModel'), form.get('capturedAt'), form.get('shortcutVersion')], ['Ariel’s MacBook Pro', 'MacBook Pro', '2026-11-06T11:03:12-05:00', '5'], type);
  }
  assert.equal(parseForm(shortcutsBody({filename: "filename*=UTF-8''Ariel%E2%80%99s%20memo.m4a"}), SHORTCUTS_TYPE).get('audio').name, 'Ariel’s memo.m4a');
  const urlencoded = parseForm(Buffer.from('text=Call%20Mom&deviceName=Ariel%E2%80%99s+Mac&capturedAt=2026-11-06T11%3A03%3A12-05%3A00'), 'application/x-www-form-urlencoded; charset=utf-8');
  assert.deepEqual([urlencoded.get('text'), urlencoded.get('deviceName')], ['Call Mom', 'Ariel’s Mac']);
  assert.throws(() => parseForm(Buffer.from('{}'), 'application/json'), {status: 415, message: 'form_required'});
  assert.throws(() => parseForm(Buffer.from('no boundary here'), 'multipart/form-data; boundary=abc'), {status: 400, message: 'invalid_form'});
});

test('capture listener accepts Shortcuts uploads, explains each rejection, and logs it without secrets', async () => {
  const {intake} = fixture();
  const logs = [];
  await serve(captureHandler(intake, {maxBytes: 4096, log: (entry) => logs.push(entry)}), async (base) => {
    const post = async (body, type, headers = {}) => {
      const response = await fetch(`${base}/capture`, {method: 'POST', body, headers: {'content-type': type, 'cf-access-client-id': 'id.access', 'cf-access-client-secret': 'shh-secret', ...headers}});
      return [response.status, (await response.json()).message];
    };
    assert.deepEqual(await post(shortcutsBody(), SHORTCUTS_TYPE), [202, 'Sent ✓ · v5']);
    assert.equal(logs.length, 0, 'accepted captures are not rejections');
    assert.deepEqual(await post(Buffer.from('text=Call%20Mom&deviceName=Mac&deviceModel=Mac&capturedAt=2026-11-06T11%3A03%3A12-05%3A00'), 'application/x-www-form-urlencoded'), [202, 'Sent ✓ · shortcut pre-v4 is outdated, v5 is available']);
    assert.deepEqual(await post(shortcutsBody({audio: ''}), SHORTCUTS_TYPE), [400, 'Recording was empty']);
    assert.deepEqual(await post(Buffer.from('audio=Recorded%20Audio&deviceName=Mac&deviceModel=Mac&capturedAt=2026-11-06T11%3A03%3A12-05%3A00'), 'application/x-www-form-urlencoded'), [400, 'Not sent: recording was not attached']);
    assert.deepEqual(await post(shortcutsBody({audio: 'plain text pretending'}), SHORTCUTS_TYPE), [415, 'Not sent: recording format not supported']);
    assert.deepEqual(await post('{}', 'application/json'), [415, 'Not sent: upload unreadable']);
    intake.guard = async () => 'silent_audio';
    assert.deepEqual(await post(shortcutsBody(), SHORTCUTS_TYPE), [400, 'Recording was silent: check the Mac\'s input device in System Settings → Sound']);
    intake.guard = async () => 'too_short';
    assert.deepEqual(await post(shortcutsBody(), SHORTCUTS_TYPE), [400, 'Recording was too short']);
    intake.guard = undefined;
    assert.deepEqual(logs.map(entry => [entry.status, entry.reason]), [[400, 'empty_audio'], [400, 'audio_not_file'], [415, 'unsupported_audio'], [415, 'form_required'], [400, 'silent_audio'], [400, 'too_short']]);
    for (const entry of logs) {
      assert.match(entry.requestId, /^[0-9a-f-]{36}$/);
      assert.ok(entry.contentType && entry.contentLength, 'framing is logged');
      const line = JSON.stringify(entry);
      for (const leak of ['shh-secret', 'id.access', 'Recorded Audio', 'ftyp', 'plain text']) assert.ok(!line.includes(leak), leak);
    }
    await intake.serial;
  });
  const broken = fixture();
  broken.intake.accept = async () => { throw new Error('disk full'); };
  const brokenLogs = [];
  await serve(captureHandler(broken.intake, {log: (entry) => brokenLogs.push(entry)}), async (base) => {
    const response = await fetch(`${base}/capture`, {method: 'POST', body: shortcutsBody(), headers: {'content-type': SHORTCUTS_TYPE}});
    assert.deepEqual([response.status, (await response.json()).message], [503, 'Mini unavailable: try again soon']);
    assert.deepEqual([brokenLogs[0].reason, brokenLogs[0].detail], ['unavailable', 'disk full']);
  });
});

// Raw upload helper: sends a multipart body in pieces so a test controls pacing and aborts.
const spoolDir = () => mkdtempSync(join(tmpdir(), 'voice-spool-'));
const wait = (ms) => new Promise(resolve => setTimeout(resolve, ms));
function rawUpload(base, body, type, {pieces = 1, gap = 0, stall = false, abort = false} = {}) {
  return new Promise((resolve, reject) => {
    const request = http.request(`${base}/capture`, {method: 'POST', headers: {'content-type': type, 'content-length': body.length + (stall ? 1000 : 0)}}, async (response) => {
      resolve([response.statusCode, JSON.parse(await new Promise(done => { let text = ''; response.on('data', c => { text += c; }).on('end', () => done(text)); }))]);
    });
    request.on('error', () => resolve(['closed']));
    (async () => {
      const size = Math.ceil(body.length / pieces);
      for (let at = 0; at < body.length; at += size) { request.write(body.subarray(at, at + size)); if (gap) await wait(gap); }
      if (abort) request.destroy(); else if (!stall) request.end();
    })().catch(reject);
  });
}
const form = async () => { const request = new Request('http://x/', {method: 'POST', body: captureForm()}); return [Buffer.from(await request.arrayBuffer()), request.headers.get('content-type')]; };

test('a slow upload that never goes idle is accepted, however long it takes', async () => {
  const {intake} = fixture(); const dir = spoolDir(); const logs = [];
  const [body, type] = await form();
  await serve(captureHandler(intake, {idleMs: 80, spoolDir: dir, log: (entry) => logs.push(entry)}), async (base) => {
    const started = Date.now();
    const [status, reply] = await rawUpload(base, body, type, {pieces: 12, gap: 40});
    assert.ok(Date.now() - started > 3 * 80, 'total time is several idle windows');
    assert.deepEqual([status, reply.status], [202, 'accepted']);
    await intake.serial;
  });
  assert.deepEqual([logs, readdirSync(dir)], [[], []]);
});

test('a stalled upload is cut as idle_timeout with its elapsed time and bytes, and leaves no spool file', async () => {
  const {intake} = fixture(); const dir = spoolDir(); const logs = [];
  const [body, type] = await form();
  await serve(captureHandler(intake, {idleMs: 60, spoolDir: dir, log: (entry) => logs.push(entry)}), async (base) => {
    assert.deepEqual(await rawUpload(base, body, type, {stall: true}), ['closed']);
    await wait(30);
  });
  assert.equal(logs.length, 1);
  assert.deepEqual([logs[0].event, logs[0].reason, logs[0].status, logs[0].receivedBytes], ['capture_rejected', 'idle_timeout', 408, body.length]);
  assert.ok(logs[0].elapsedMs >= 50 && logs[0].elapsedMs < 1000, `elapsedMs ${logs[0].elapsedMs}`);
  assert.deepEqual(readdirSync(dir), []);
});

test('a client abort is logged as aborted and leaves no spool file', async () => {
  const {intake} = fixture(); const dir = spoolDir(); const logs = [];
  const [body, type] = await form();
  await serve(captureHandler(intake, {idleMs: 5000, spoolDir: dir, log: (entry) => logs.push(entry)}), async (base) => {
    await rawUpload(base, body, type, {pieces: 4, gap: 10, stall: true, abort: true});
    await wait(50);
  });
  assert.deepEqual([logs.length, logs[0].reason, logs[0].receivedBytes > 0], [1, 'aborted', true]);
  assert.equal(typeof logs[0].elapsedMs, 'number');
  assert.deepEqual(readdirSync(dir), []);
});

test('an oversize upload answers 413 and leaves no spool file', async () => {
  const {intake} = fixture(); const dir = spoolDir(); const logs = [];
  await serve(captureHandler(intake, {maxBytes: 4096, spoolDir: dir, log: (entry) => logs.push(entry)}), async (base) => {
    const response = await fetch(`${base}/capture`, {method: 'POST', body: captureForm({audio: Buffer.alloc(200 * 1024, 1)})});
    assert.equal(response.status, 413);
  });
  assert.deepEqual([logs[0].reason, logs[0].receivedBytes > 4096], ['oversized', true]);
  assert.deepEqual(readdirSync(dir), []);
});

test('a spooled upload gives intake.accept the same form as parsing the body directly, and startup clears stale spool files', async () => {
  const {intake} = fixture(); const dir = spoolDir();
  const [body, type] = await form();
  let seen;
  intake.accept = async (value) => { seen = value; assert.deepEqual(readdirSync(dir), [], 'spool file is gone before intake runs'); return {status: 'accepted', captureId: 'c1', shortcutVersion: 5}; };
  await serve(captureHandler(intake, {spoolDir: dir, log: () => {}}), async (base) => {
    assert.equal((await rawUpload(base, body, type, {pieces: 3}))[0], 202);
  });
  const direct = parseForm(body, type);
  assert.deepEqual([...seen.keys()], [...direct.keys()]);
  for (const key of direct.keys()) {
    const [a, b] = [seen.get(key), direct.get(key)];
    assert.deepEqual(a instanceof File ? [a.name, a.type, Buffer.from(await a.arrayBuffer())] : a, b instanceof File ? [b.name, b.type, Buffer.from(await b.arrayBuffer())] : b, key);
  }
  const stale = ['upload-0b7c1c0e-3c2a-4a3e-9d2b-5a1d7e9f0a11.part', 'keep.txt'];
  for (const name of stale) writeFileSync(join(dir, name), 'x');
  await clearSpool(dir);
  assert.deepEqual([existsSync(join(dir, stale[0])), existsSync(join(dir, stale[1]))], [false, true]);
});

// A stand-in for a route that reads a body: it answers 200 once the whole body has arrived.
const swallow = (request, response) => { request.resume().on('end', () => response.writeHead(200, {'content-type': 'application/json'}).end('{"status":"read"}')); };
function slowPut(base, path, {pieces, gap}) {
  return new Promise((resolve) => {
    const request = http.request(`${base}${path}`, {method: 'PUT', headers: {'content-length': pieces}}, (response) => { response.resume().on('end', () => resolve(response.statusCode)); });
    request.on('error', () => resolve('closed'));
    (async () => { for (let sent = 0; sent < pieces && !request.destroyed; sent += 1) { request.write('x'); await wait(gap); } if (!request.destroyed) request.end(); })();
  });
}

test('the private listener cuts a request that outlasts the whole-request limit, except a video upload', async () => {
  const {intake} = fixture();
  await serve(audioHandler(intake, {deviceCapture: swallow, video: swallow, requestLimitMs: 120}), async (base) => {
    assert.ok([408, 'closed'].includes(await slowPut(base, '/device/capture', {pieces: 12, gap: 40})), 'a capture that takes four limits is cut');
    assert.equal(await slowPut(base, `/device/video/${'a'.repeat(32)}/takes/1`, {pieces: 12, gap: 40}), 200, 'a movie takes as long as it takes');
    assert.equal(await slowPut(base, '/device/capture', {pieces: 2, gap: 10}), 200, 'a capture inside the limit is untouched');
  });
});

test('the Devices page is still served after a deploy removes the build directory under the running service', async () => {
  const page = mkdtempSync(join(tmpdir(), 'devices-page-'));
  cpSync(new URL('./devices/', import.meta.url), page, {recursive: true});
  const handler = devicesHandler({list: () => []}, {page});
  rmSync(page, {recursive: true});
  await serve(handler, async (base) => {
    for (const path of ['/devices/', '/devices/devices.js', '/devices/devices.css']) {
      const answer = await fetch(base + path);
      assert.equal(answer.status, 200, path);
      assert.ok((await answer.arrayBuffer()).byteLength > 0, path);
    }
  });
});

test('a failure after a response has started ends that response and the service keeps answering', async () => {
  const {intake} = fixture();
  const {captureId} = await intake.accept(captureForm());
  rmSync(intake.store.get(captureId).evidence_path);
  await serve(audioHandler(intake), async (base) => {
    await assert.rejects(fetch(`${base}/audio/${captureId}`).then(answer => answer.arrayBuffer()), 'the original is gone, so the response is cut');
    assert.equal((await fetch(`${base}/audio/${'0'.repeat(32)}`)).status, 404, 'the listener is still up');
  });
  const started = {headersSent: true, destroyed: false, destroy() { this.destroyed = true; }, writeHead() { throw new Error('headers already sent'); }};
  await devicesHandler({list: () => { throw new Error('boom'); }}, {page: new URL('./devices/', import.meta.url).pathname})({method: 'GET', url: '/devices/list', headers: {}}, started);
  assert.equal(started.destroyed, true, 'no second status is written');
});
