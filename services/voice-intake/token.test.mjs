import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import {readFileSync, readdirSync} from 'node:fs';
import {join} from 'node:path';
import {DatabaseSync} from 'node:sqlite';
import {Store} from './intake.mjs';
import {accessTokenId, captureHandler} from './server.mjs';
import {captureForm, fixture} from './fixture.mjs';

const b64 = (value) => Buffer.from(JSON.stringify(value)).toString('base64url');
// The edge forwards a signed token; only its claims are read here, so the signature part is a placeholder.
const jwt = (claims) => `${b64({alg: 'RS256'})}.${b64(claims)}.c2ln`;
const TOKEN = '0123456789abcdef0123456789abcdef.access';

async function serve(handler, run) {
  const server = http.createServer(handler);
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  try { return await run(`http://127.0.0.1:${server.address().port}`); } finally { server.close(); }
}
const evidenceJson = (root) => {
  const walk = (dir) => readdirSync(dir, {withFileTypes: true}).flatMap((e) => (e.isDirectory() ? walk(join(dir, e.name)) : [join(dir, e.name)]));
  return JSON.parse(readFileSync(walk(join(root, 'evidence')).find((f) => f.endsWith('.json')), 'utf8'));
};

test('the service token ID comes from the signed token the edge forwards, and only from its common_name', () => {
  assert.equal(accessTokenId(jwt({common_name: TOKEN, email: 'someone@example.test'})), TOKEN);
  for (const bad of [undefined, '', 'nonsense', 'a.b.c', jwt({}), jwt({common_name: 42}), jwt({common_name: 'has space'}), jwt({common_name: 'x'.repeat(201)}),
    jwt({email: 'owner@example.test'})]) assert.equal(accessTokenId(bad), null);
});

test('a capture records the token that sent it in the ledger and the evidence record', async () => {
  const {root, intake, logs} = fixture();
  await serve(captureHandler(intake, {log: (entry) => logs.push(entry)}), async (base) => {
    const response = await fetch(`${base}/capture`, {method: 'POST', headers: {'cf-access-jwt-assertion': jwt({common_name: TOKEN})}, body: captureForm()});
    const {captureId} = await response.json();
    assert.equal(intake.store.get(captureId).token_id, TOKEN);
    assert.equal(evidenceJson(root).tokenId, TOKEN);
    assert.deepEqual(intake.store.db.prepare('SELECT id FROM voice_captures WHERE token_id=?').all(TOKEN).map((r) => r.id), [captureId]);
  });
});

test('a request with no token, or an unreadable one, is still accepted and records none', async () => {
  const {intake} = fixture();
  await serve(captureHandler(intake, {log: () => {}}), async (base) => {
    const bare = await fetch(`${base}/capture`, {method: 'POST', body: captureForm()});
    assert.equal(bare.status, 202);
    assert.equal(intake.store.get((await bare.json()).captureId).token_id, null);
    const junk = await fetch(`${base}/capture`, {method: 'POST', headers: {'cf-access-jwt-assertion': 'junk'}, body: captureForm({capturedAt: '2026-11-06T11:05:00-05:00'})});
    assert.equal(junk.status, 202);
    assert.equal(intake.store.get((await junk.json()).captureId).token_id, null);
  });
});

test('a retry under another token does not rewrite who sent the first copy', async () => {
  const {intake} = fixture();
  const first = await intake.accept(captureForm(), {tokenId: 'first.access'});
  assert.equal((await intake.accept(captureForm(), {tokenId: 'second.access'})).status, 'duplicate');
  assert.equal(intake.store.get(first.captureId).token_id, 'first.access');
});

test('rejections never log the Access token', async () => {
  const {intake} = fixture();
  const logs = [];
  await serve(captureHandler(intake, {log: (entry) => logs.push(entry)}), async (base) => {
    await fetch(`${base}/capture`, {method: 'POST', headers: {'cf-access-jwt-assertion': jwt({common_name: TOKEN}), 'content-type': 'text/plain'}, body: 'nope'});
  });
  assert(logs.length > 0);
  assert(!JSON.stringify(logs).includes(TOKEN));
});

test('a ledger from before token IDs gains the column and keeps its rows', () => {
  const {root} = fixture();
  const path = join(root, 'old.sqlite3');
  const old = new DatabaseSync(path);
  old.exec(`CREATE TABLE voice_captures (id TEXT PRIMARY KEY, kind TEXT NOT NULL, device_name TEXT NOT NULL, device_model TEXT NOT NULL,
    captured_at TEXT NOT NULL, received_at TEXT NOT NULL, updated_at TEXT NOT NULL, evidence_path TEXT NOT NULL, media_type TEXT NOT NULL,
    bytes INTEGER NOT NULL, sha256 TEXT NOT NULL, state TEXT NOT NULL, reason TEXT, attempts INTEGER NOT NULL DEFAULT 0);
    INSERT INTO voice_captures (id, kind, device_name, device_model, captured_at, received_at, updated_at, evidence_path, media_type, bytes, sha256, state)
    VALUES ('a1', 'audio', 'd', 'm', 't', 't', 't', '/x', 'audio/mp4', 1, 's', 'dispatched');`);
  old.close();
  const store = new Store(path);
  assert.equal(store.get('a1').token_id, null);
  store.close();
});
