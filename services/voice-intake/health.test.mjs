import test from 'node:test';
import assert from 'node:assert/strict';
import {existsSync, mkdtempSync, readFileSync, readdirSync, statSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {JPEG, captureForm, fixture, itemForm} from './fixture.mjs';
import {MAX_HEALTH_BYTES, healthImporter, healthType, normalizeCapture} from './intake.mjs';

// An Apple Health document from the iPhone app, made up. Nothing here is anyone's body.
const document = (extra = {}) => ({schema: 'humanware.apple-health/1', generatedAt: '2026-11-06T16:00:00Z', timeZone: 'America/New_York', fromDay: '2026-10-24', toDay: '2026-11-06',
  days: [{day: '2026-11-05', activeKcal: 500, restingKcal: 1700, steps: 8000}], ...extra});
const bytes = (value = document()) => Buffer.from(JSON.stringify(value));
const health = (fields = {}) => itemForm({file: bytes(), fileName: 'apple-health.json', context: 'health', ...fields});
const OPTS = {maxBytes: 8 * 1024 * 1024, now: new Date('2026-11-06T16:05:00Z')};

test('only the health context may carry JSON, and only the app\'s document', async () => {
  assert.equal((await normalizeCapture(health(), OPTS)).kind, 'health');
  for (const fields of [{file: bytes()}, {file: bytes(), context: 'meal'}]) {
    await assert.rejects(normalizeCapture(itemForm(fields), OPTS), {status: 415, message: 'unsupported_file'}, 'JSON is not a file unless it is marked health');
  }
  for (const other of [bytes({schema: 'something-else'}), bytes({days: []}), Buffer.from('{"schema": "humanware.apple-health/1"'), Buffer.from('[1]'), Buffer.from('plain'),
    bytes(document({padding: 'x'.repeat(MAX_HEALTH_BYTES)}))]) {
    assert.equal(healthType(other), null);
    await assert.rejects(normalizeCapture(health({file: other}), OPTS), {status: 415, message: 'unsupported_file'});
  }
  const photo = await normalizeCapture(health({file: JPEG}), OPTS);
  assert.deepEqual([photo.kind, photo.context], ['photo', 'health'], 'a photo marked health is a photo, as before');
});

test('a health document is stored as evidence, handed to the importer by code, and posts nothing and starts no turn', async () => {
  const imported = [];
  const {intake, posts, updates, calls, logs} = fixture({importHealth: async (path) => { imported.push(path); return {created: 1}; }});
  const first = await intake.accept(health());
  assert.deepEqual([first.status, first.client], ['accepted', 'ios/1.0 (1)']);
  assert.equal((await intake.accept(health())).status, 'duplicate');
  await intake.drain();
  await intake.idle();
  const row = intake.store.get(first.captureId);
  assert.deepEqual([row.state, row.kind, row.media_type, row.context, row.reason], ['imported', 'health', 'application/json', 'health', null]);
  assert.match(row.evidence_path, /evidence\/2026\/11\/[0-9a-f]{32}\.health$/);
  assert.deepEqual(JSON.parse(readFileSync(row.evidence_path)), document(), 'the document is kept byte for byte');
  assert.equal(statSync(row.evidence_path).mode & 0o777, 0o600);
  assert.equal(JSON.parse(readFileSync(row.evidence_path.replace(/\.health$/, '.json'))).context, 'health');
  assert.deepEqual(imported, [row.evidence_path], 'once');
  assert.deepEqual([posts, updates, calls], [[], [], []], 'no Slack root, no reply, no agent turn');
  assert.ok(!existsSync(join(intake.requestsDir, first.captureId)));
  assert.deepEqual(logs.map(entry => entry.event), ['health_imported']);
  assert.deepEqual(intake.store.health(), {sqlite: true, open: 0, held: 0}, 'an imported document is not held and not open');
});

test('an importer failure is retried, then held with a bounded reason and logged', async () => {
  let tries = 0;
  const {intake, posts, calls, logs} = fixture({config: {maxAttempts: 3}, importHealth: async () => { tries += 1; throw new Error(`health: apple_health: ${'x'.repeat(500)}`); }});
  const sent = await intake.accept(health());
  await intake.drain();
  assert.equal(intake.store.get(sent.captureId).state, 'received');
  await intake.drain();
  await intake.drain();
  const row = intake.store.get(sent.captureId);
  assert.deepEqual([row.state, row.reason, row.attempts, tries], ['held', 'health_import_failed', 3, 3]);
  assert.deepEqual([posts, calls], [[], []]);
  assert.equal(logs.length, 3);
  assert.ok(logs.every(entry => entry.event === 'health_import_failed' && entry.detail.length <= 200));
  assert.deepEqual(intake.store.health(), {sqlite: true, open: 0, held: 1}, 'the service\'s health check reports it');
  await intake.drain();
  assert.equal(tries, 3, 'a held document is not tried again');
});

test('without an importer a health document is held, never posted', async () => {
  const {intake, posts, calls} = fixture({config: {maxAttempts: 1}});
  const sent = await intake.accept(health());
  await intake.drain();
  assert.deepEqual([intake.store.get(sent.captureId).state, intake.store.get(sent.captureId).reason, posts, calls], ['held', 'health_import_failed', [], []]);
});

test('the real importer writes the document to the health log, and a second send changes nothing', async () => {
  const data = mkdtempSync(join(tmpdir(), 'voice-intake-health-'));
  const importHealth = healthImporter({python: 'python3', timeZone: 'America/New_York', dataRoot: data});
  const {intake, posts, calls} = fixture({importHealth});
  const mine = () => readdirSync(join(data, 'evidence/health/events')).filter(name => name.endsWith('.jsonl')).flatMap(name => readFileSync(join(data, 'evidence/health/events', name), 'utf8').trim().split('\n').map(JSON.parse));
  const sent = await intake.accept(health());
  await intake.drain();
  assert.equal(intake.store.get(sent.captureId).state, 'imported');
  const [entry, ...rest] = mine();
  assert.deepEqual([rest.length, entry.source, entry.domain, entry.externalId, entry.payload.totalCalories, entry.payload.via], [0, 'apple_health', 'activity', 'activity:2026-11-05', 2200, 'Apple Health']);
  assert.ok(existsSync(join(data, 'operations/state/health/apple_health.json')));
  const again = await intake.accept(health({capturedAt: '2026-11-06T10:34:12-05:00'}));
  await intake.drain();
  assert.equal(intake.store.get(again.captureId).state, 'imported');
  assert.equal(mine().length, 1, 'the same day sent again adds no entry');
  assert.deepEqual([posts, calls], [[], []]);
  assert.deepEqual(await importHealth(intake.store.get(sent.captureId).evidence_path).then(counts => [counts.created, counts.unchanged]), [0, 1]);
  await assert.rejects(healthImporter({python: 'python3', timeZone: 'America/New_York', dataRoot: data})(join(data, 'missing.health')), /cannot read missing\.health/);
});

test('every other capture still moves through the same path as before', async () => {
  const {intake, posts, calls} = fixture({importHealth: async () => { throw new Error('must not run'); }});
  const voice = await intake.accept(captureForm());
  const photo = await intake.accept(itemForm({file: JPEG, context: 'health', capturedAt: '2026-11-06T11:04:00-05:00'}));
  await intake.drain();
  await intake.idle();
  assert.deepEqual([voice, photo].map(({captureId}) => intake.store.get(captureId).state), ['dispatched', 'dispatched']);
  assert.equal(calls.length, 2);
  assert.equal(posts.filter(post => post.part === 'root').length, 2);
});
