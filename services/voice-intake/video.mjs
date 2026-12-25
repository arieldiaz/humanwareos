import {createHash, randomUUID} from 'node:crypto';
import {execFile} from 'node:child_process';
import {createReadStream} from 'node:fs';
import {chmod, copyFile, constants, link, mkdir, mkdtemp, open, readFile, readdir, rename, rm, rmdir, stat, statfs, writeFile} from 'node:fs/promises';
import {join} from 'node:path';
import {promisify} from 'node:util';
import {DEVICE_VIDEO_PATH} from './devices.mjs';

// A video session: one sitting on a tripod, sent by a paired device as whole movie files and a manifest, over the
// private network only. The contract is docs/video-sessions.md. A finished session becomes one row in the capture
// ledger (kind `video`) that the ordinary worker posts, so the thread, its metadata and the optional agent turn
// are the capture pipeline's own; this file owns the wire, the originals, the time lapse and the read-back.

const run = promisify(execFile);
const GIB = 1024 ** 3;
export const VIDEO_DEFAULTS = {maxTakeBytes: 32 * GIB, minFreeBytes: 20 * GIB, warnBytes: 100 * GIB};
const MANIFEST_SCHEMA = 'humanware.video-session/1';
const MAX_MANIFEST_BYTES = 256 * 1024;
const MAX_NOTE_CHARS = 20_000;
const TAKE_ROUTE = /^\/device\/video\/([0-9a-f]{32})\/takes\/([1-9][0-9]?)$/;
const MANIFEST_ROUTE = /^\/device\/video\/([0-9a-f]{32})$/;
const READ_ROUTE = /^\/video\/([0-9a-f]{32})(\/(?:timelapse\.mp4|poster\.jpg|take\/[1-9][0-9]?)?)?$/;
// The routes this file answers; the originals listener mounts them, the capture listener never does.
export const VIDEO_ROUTE = /^\/(device\/video|video)(\/|$)/;
const ENDED_BY = ['stop', 'interrupted', 'background', 'thermal', 'storage', 'error', 'recovered'];
// Why a take ended, in words the owner reads in the thread.
const ENDED_WHY = {stop: null, interrupted: 'it was interrupted', background: 'the app left the screen', thermal: 'the phone got too hot',
  storage: 'the phone ran low on room', error: 'a recording error', recovered: 'it was recovered after a crash'};
// `ftyp` major brands of a QuickTime or MP4 movie. A photo (heic, mif1) or a sound file (M4A ) is not one.
const MOVIE_BRAND = /^(qt  |isom|iso[2-9]|mp4[12]|avc1|M4V[ HP])$/;
const HEADERS = {'cache-control': 'no-store', 'referrer-policy': 'no-referrer', 'x-content-type-options': 'nosniff'};
const MESSAGES = {
  malformed_signature: 'Not sent: this device is not paired', unknown_device: 'Not sent: this device is not paired', revoked_device: 'Not sent: this device is not paired',
  bad_signature: 'Not sent: this device is not paired', oversized: 'Not sent: too large', unsupported_video: 'Not sent: only movies are accepted',
  body_mismatch: 'Not sent: upload damaged', insufficient_storage: 'The mini is nearly full: it will retry', busy: 'Busy: it will retry', idle_timeout: 'Not sent: upload stalled',
  aborted: 'Not sent: upload interrupted', unavailable: 'Mini unavailable: try again soon',
};
const sha = (value) => createHash('sha256').update(value).digest('hex');
const reject = (status, reason, extra = {}) => Object.assign(new Error(reason), {status, ...extra});
const send = (response, status, value, headers = {}) => {
  response.writeHead(status, {...HEADERS, 'content-type': 'application/json; charset=utf-8', ...headers});
  response.end(JSON.stringify(value));
};

// The movie type, from the first twelve bytes: a size, `ftyp`, and a movie brand. Never from the client's word.
export function movieType(head) {
  if (head.length < 12 || head.subarray(4, 8).toString('latin1') !== 'ftyp') return null;
  const brand = head.subarray(8, 12).toString('latin1');
  return MOVIE_BRAND.test(brand) ? {mediaType: brand === 'qt  ' ? 'video/quicktime' : 'video/mp4'} : null;
}

// How much of the volume is free for the owner's files. A caller may supply its own reader.
export async function freeBytes(path) {
  const {bavail, bsize} = await statfs(path);
  return bavail * bsize;
}

export const capitalized = (text) => text[0].toUpperCase() + text.slice(1);
// The thread's root and the page's heading: `Tennis · 1 h 2 min`, or `Video session · 1 h 2 min` before the owner has tagged it.
export const sessionTitle = ({label, startedAt, endedAt}) => `${label ? capitalized(label.replace(/-/g, ' ')) : 'Video session'} · ${formatDuration((Date.parse(endedAt) - Date.parse(startedAt)) / 1000)}`;
export function formatBytes(bytes) {
  if (bytes >= 1e9) return `${(bytes / 1e9).toFixed(bytes >= 1e10 ? 0 : 1)} GB`;
  if (bytes >= 1e6) return `${Math.round(bytes / 1e6)} MB`;
  return `${Math.max(1, Math.round(bytes / 1e3))} kB`;
}
// `1 h 2 min`, `45 min`, `2 h`: whole minutes, at least one.
export function formatDuration(seconds) {
  const minutes = Math.max(1, Math.round(seconds / 60));
  const hours = Math.floor(minutes / 60);
  return hours ? `${hours} h${minutes % 60 ? ` ${minutes % 60} min` : ''}` : `${minutes} min`;
}
// The time lapse runs about a minute, and never less than eight times faster than the take.
export const MIN_SPEED = 8;
export const TARGET_SECONDS = 60;
export const speedFor = (seconds) => Math.max(MIN_SPEED, seconds / TARGET_SECONDS);

const place = ({city, state, name} = {}) => (city && state ? `${city}, ${state}` : city ?? state ?? name ?? null);
const monthIn = (iso, timeZone) => {
  const parts = Object.fromEntries(new Intl.DateTimeFormat('en-US', {timeZone, year: 'numeric', month: '2-digit'}).formatToParts(new Date(iso)).map(p => [p.type, p.value]));
  return [parts.year, parts.month];
};
const clean = (value, max) => String(value ?? '').replace(/[\x00-\x1f\x7f]/g, ' ').replace(/\s+/g, ' ').trim().slice(0, max);
const iso = (value, name) => {
  if (typeof value !== 'string' || !/^\d{4}-\d\d-\d\dT/.test(value) || !Number.isFinite(Date.parse(value))) throw reject(400, 'invalid_manifest', {reason: name});
  return new Date(value).toISOString();
};
const integer = (value, name, min, max) => {
  if (!Number.isSafeInteger(value) || value < min || value > max) throw reject(400, 'invalid_manifest', {reason: name});
  return value;
};

// The manifest as the service keeps it: only known fields, in a fixed order, so a repeat of the same manifest is the same text.
export function parseManifest(value, sessionId) {
  const bad = (reason) => reject(400, 'invalid_manifest', {reason});
  if (!value || typeof value !== 'object' || Array.isArray(value)) throw bad('body');
  if (value.schema !== MANIFEST_SCHEMA) throw bad('schema');
  if (value.sessionId !== sessionId) throw bad('sessionId');
  // The label is added after recording, so a session may have none.
  if (value.label != null && (typeof value.label !== 'string' || !/^[a-z0-9-]{1,32}$/.test(value.label))) throw bad('label');
  if (value.note != null && (typeof value.note !== 'string' || value.note.length > MAX_NOTE_CHARS)) throw bad('note');
  const startedAt = iso(value.startedAt, 'startedAt'), endedAt = iso(value.endedAt, 'endedAt');
  if (endedAt < startedAt) throw bad('endedAt');
  if (!Array.isArray(value.takes) || !value.takes.length || value.takes.length > 99) throw bad('takes');
  const seen = new Set();
  const takes = value.takes.map((take) => {
    if (!take || typeof take !== 'object') throw bad('takes');
    const index = integer(take.index, 'takes.index', 1, 99);
    if (seen.has(index)) throw bad('takes.index');
    seen.add(index);
    if (typeof take.sha256 !== 'string' || !/^[0-9a-f]{64}$/.test(take.sha256)) throw bad('takes.sha256');
    if (!ENDED_BY.includes(take.endedBy)) throw bad('takes.endedBy');
    if (typeof take.durationSeconds !== 'number' || !Number.isFinite(take.durationSeconds) || take.durationSeconds < 0 || take.durationSeconds > 1e6) throw bad('takes.durationSeconds');
    return {index, bytes: integer(take.bytes, 'takes.bytes', 1, Number.MAX_SAFE_INTEGER), sha256: take.sha256, startedAt: iso(take.startedAt, 'takes.startedAt'),
      durationSeconds: take.durationSeconds, endedBy: take.endedBy};
  }).sort((a, b) => a.index - b.index);
  const manifest = {schema: MANIFEST_SCHEMA, sessionId, label: value.label ?? null, note: value.note?.trim() || null, startedAt, endedAt, client: clean(value.client, 100) || null, takes};
  const where = value.location;
  if (where != null) {
    if (typeof where !== 'object' || Array.isArray(where)) throw bad('location');
    const {latitude, longitude} = where;
    const found = latitude != null || longitude != null;
    if (found && !(Number.isFinite(latitude) && Math.abs(latitude) <= 90 && Number.isFinite(longitude) && Math.abs(longitude) <= 180)) throw bad('location');
    manifest.location = {latitude: found ? latitude : null, longitude: found ? longitude : null, city: clean(where.city, 100) || null, state: clean(where.state, 100) || null, name: clean(where.name, 100) || null};
  }
  const settings = value.settings;
  if (settings != null) {
    if (typeof settings !== 'object' || Array.isArray(settings)) throw bad('settings');
    const number = (key) => (Number.isFinite(settings[key]) ? settings[key] : null);
    manifest.settings = {width: number('width'), height: number('height'), fps: number('fps'), codec: clean(settings.codec, 32) || null,
      videoBitRate: number('videoBitRate'), audio: typeof settings.audio === 'boolean' ? settings.audio : null, lens: clean(settings.lens, 32) || null};
  }
  if (value.events != null) {
    if (!Array.isArray(value.events) || value.events.length > 200) throw bad('events');
    manifest.events = value.events.map(event => ({at: iso(event?.at, 'events.at'), kind: clean(event.kind, 32), detail: clean(event.detail, 200) || null}));
  }
  return manifest;
}

const stored = (db, sessionId) => db.prepare('SELECT * FROM video_takes WHERE session_id=? ORDER BY idx').all(sessionId);
const sessionRow = (db, sessionId) => db.prepare('SELECT * FROM video_sessions WHERE id=?').get(sessionId);

// The lines a thread's first reply carries after the link: how big, how many takes, and each gap between takes.
export function videoFacts(db, sessionId) {
  const session = sessionRow(db, sessionId), manifest = JSON.parse(session.manifest);
  const bytes = stored(db, sessionId).reduce((sum, take) => sum + take.bytes, 0);
  const lines = [`${formatBytes(bytes)} · ${manifest.takes.length} ${manifest.takes.length === 1 ? 'take' : 'takes'}`];
  manifest.takes.slice(1).forEach((next, at) => {
    const previous = manifest.takes[at];
    const gap = (Date.parse(next.startedAt) - Date.parse(previous.startedAt)) / 1000 - previous.durationSeconds;
    if (gap < 5) return;
    const why = ENDED_WHY[previous.endedBy];
    lines.push(`Gap of ${formatDuration(gap)} between take ${previous.index} and take ${next.index}${why ? ` (${why})` : ''}.`);
  });
  return lines;
}

// What the agent's private request record says about the session. The footage itself is never part of a turn.
export function videoRecord(db, sessionId) {
  const session = sessionRow(db, sessionId), manifest = JSON.parse(session.manifest), files = new Map(stored(db, sessionId).map(take => [take.idx, take]));
  return {label: manifest.label, startedAt: manifest.startedAt, endedAt: manifest.endedAt, settings: manifest.settings ?? null, events: manifest.events ?? [],
    takes: manifest.takes.map(take => ({index: take.index, path: files.get(take.index)?.path, bytes: take.bytes, startedAt: take.startedAt, durationSeconds: take.durationSeconds, endedBy: take.endedBy})),
    footageSupplied: false, footageNote: 'The footage was not supplied to this turn and must not be sent to any model or service. Act on the note; the session page shows the time lapse.'};
}

export class VideoSessions {
  constructor({db, intake, devices, evidenceRoot, derivedRoot, spoolDir, timeZone, config = {}, ffmpeg = '/opt/homebrew/bin/ffmpeg', ffprobe = '/opt/homebrew/bin/ffprobe',
    maxAttempts = 5, free = freeBytes, notify, log = (entry) => console.error(JSON.stringify(entry))}) {
    Object.assign(this, {db, intake, devices, evidenceRoot, derivedRoot, spoolDir, timeZone, ffmpeg: config.ffmpeg ?? ffmpeg, ffprobe: config.ffprobe ?? ffprobe, maxAttempts, free, notify, log});
    this.maxTakeBytes = config.maxTakeBytes ?? VIDEO_DEFAULTS.maxTakeBytes;
    this.minFreeBytes = config.minFreeBytes ?? VIDEO_DEFAULTS.minFreeBytes;
    this.warnBytes = config.warnBytes ?? VIDEO_DEFAULTS.warnBytes;
    this.encoder = config.encoder ?? 'h264_videotoolbox';
    this.hwaccel = config.hwaccel ?? 'videotoolbox';
    this.deriveTimeoutMs = config.deriveTimeoutMs ?? 600_000;
    this.incoming = join(evidenceRoot, '.incoming');
    this.serial = Promise.resolve();
    // A session is `receiving` until its manifest lists only stored takes, then `complete`: filed, derived and handed to the capture
    // ledger in that order, each step recorded so a crash or a retry repeats nothing. `held` is a derive that failed `maxAttempts` times.
    db.exec(`CREATE TABLE IF NOT EXISTS video_sessions (
        id TEXT PRIMARY KEY, device_id TEXT NOT NULL, created_at TEXT NOT NULL, updated_at TEXT NOT NULL, state TEXT NOT NULL,
        manifest TEXT, manifest_at TEXT, directory TEXT, filed_at TEXT, derived_at TEXT, queued_at TEXT, attempts INTEGER NOT NULL DEFAULT 0, reason TEXT);
      CREATE TABLE IF NOT EXISTS video_takes (
        session_id TEXT NOT NULL, idx INTEGER NOT NULL, bytes INTEGER NOT NULL, sha256 TEXT NOT NULL, media_type TEXT NOT NULL, path TEXT NOT NULL,
        created_at TEXT NOT NULL, PRIMARY KEY (session_id, idx));`);
  }

  held() { return this.db.prepare(`SELECT count(*) AS n FROM video_sessions WHERE state='held'`).get().n; }
  session(id) { return sessionRow(this.db, id); }
  take(id, index) { return this.db.prepare('SELECT * FROM video_takes WHERE session_id=? AND idx=?').get(id, index); }
  stored(id) { return stored(this.db, id); }
  total() { return this.db.prepare('SELECT coalesce(sum(bytes), 0) AS n FROM video_takes').get().n; }
  now() { return new Date().toISOString(); }
  sessionUrl(id) { return this.intake.videoUrl(id); }

  // Whether `extra` more bytes would still leave the volume above the floor.
  async roomFor(extra) {
    await mkdir(this.spoolDir, {recursive: true, mode: 0o700});
    return (await this.free(this.spoolDir)) - extra >= this.minFreeBytes;
  }

  // The session this device may add to: its own, or a new one. Another device's session id is refused, never joined.
  claim(id, deviceId) {
    const at = this.now();
    this.db.prepare(`INSERT OR IGNORE INTO video_sessions (id, device_id, created_at, updated_at, state) VALUES (?, ?, ?, ?, 'receiving')`).run(id, deviceId, at, at);
    return this.session(id).device_id === deviceId;
  }

  async sameBytes(path, digest) {
    const hash = createHash('sha256');
    for await (const chunk of createReadStream(path)) hash.update(chunk);
    return hash.digest('hex') === digest;
  }

  // A spooled take, now whole, verified and of the right type, is filed create-only under .incoming: its month is the session's
  // `startedAt`, which only the manifest knows, so the take moves to its dated folder when the session completes. A crash between
  // the file and its ledger row leaves the same bytes, which the retried upload finds and keeps.
  async storeTake({sessionId, index, deviceId, spool, bytes, sha256, mediaType}) {
    if (!this.claim(sessionId, deviceId)) return {status: 'session_conflict'};
    const known = this.take(sessionId, index);
    if (known) return {status: known.sha256 === sha256 ? 'duplicate' : 'conflict'};
    if (this.session(sessionId).state !== 'receiving') return {status: 'session_complete'};
    const directory = join(this.incoming, sessionId);
    await mkdir(directory, {recursive: true, mode: 0o700});
    const target = join(directory, `take-${index}.mov`);
    let created = true;
    try {
      await link(spool, target);
    } catch (error) {
      if (error.code === 'EEXIST') {
        if (!await this.sameBytes(target, sha256)) return {status: 'conflict'};
        created = false;
      } else if (error.code === 'EXDEV') {
        await copyFile(spool, target, constants.COPYFILE_EXCL);
        await chmod(target, 0o600);
      } else throw error;
    }
    // Another request may have decided while the file moved.
    const raced = this.take(sessionId, index);
    if (raced) return {status: raced.sha256 === sha256 ? 'duplicate' : 'conflict'};
    if (this.session(sessionId).state !== 'receiving') {
      if (created) await rm(target, {force: true});
      return {status: 'session_complete'};
    }
    const before = this.total();
    this.db.prepare('INSERT INTO video_takes (session_id, idx, bytes, sha256, media_type, path, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)')
      .run(sessionId, index, bytes, sha256, mediaType, target, this.now());
    if (before < this.warnBytes && before + bytes >= this.warnBytes) this.warn(before + bytes);
    return {status: 'stored'};
  }

  // One notice when stored sessions pass the warning level; nothing is deleted. A failed post is logged, not retried.
  warn(total) {
    this.log({at: this.now(), event: 'video_storage_warning', bytes: total});
    Promise.resolve(this.notify?.(`Video sessions on the mini now take ${formatBytes(total)}, past the ${formatBytes(this.warnBytes)} notice level. Nothing is deleted automatically; remove old sessions when you want the room.`))
      .catch(error => this.log({at: this.now(), event: 'video_notice_failed', detail: String(error.message).slice(0, 200)}));
  }

  // A manifest arrives before or after the takes; a later one replaces an earlier one until the session is complete.
  submit({sessionId, deviceId, manifest}) {
    if (!this.claim(sessionId, deviceId)) return {status: 409, body: {error: 'session_conflict'}};
    const session = this.session(sessionId), text = JSON.stringify(manifest);
    if (session.state !== 'receiving') return session.manifest === text ? {status: 200, body: {status: 'complete'}, complete: true} : {status: 409, body: {error: 'session_complete'}};
    const files = new Map(this.stored(sessionId).map(take => [take.idx, take]));
    const mismatched = manifest.takes.filter(take => files.has(take.index) && (files.get(take.index).bytes !== take.bytes || files.get(take.index).sha256 !== take.sha256)).map(take => take.index);
    if (mismatched.length) return {status: 409, body: {error: 'take_mismatch', takes: mismatched}};
    const at = this.now();
    this.db.prepare('UPDATE video_sessions SET manifest=?, manifest_at=?, updated_at=? WHERE id=?').run(text, at, at, sessionId);
    const missing = manifest.takes.filter(take => !files.has(take.index)).map(take => take.index);
    if (missing.length) return {status: 202, body: {status: 'accepted', missingTakes: missing}};
    this.db.prepare(`UPDATE video_sessions SET state='complete', updated_at=? WHERE id=? AND state='receiving'`).run(at, sessionId);
    return {status: 200, body: {status: 'complete'}, complete: true};
  }

  // Moves the listed takes to <evidenceRoot>/YYYY/MM/<sessionId>/take-<n>.mov (create-only, mode 0600) and writes session.json beside
  // them. Repeating it after a crash finds each file where the ledger says and changes nothing.
  async file(sessionId) {
    const session = this.session(sessionId);
    if (session.filed_at) return;
    const manifest = JSON.parse(session.manifest), [year, month] = monthIn(manifest.startedAt, this.timeZone ?? 'UTC');
    const directory = join(this.evidenceRoot, year, month, sessionId);
    await mkdir(directory, {recursive: true, mode: 0o700});
    const listed = new Set(manifest.takes.map(take => take.index));
    for (const take of this.stored(sessionId).filter(take => listed.has(take.idx))) {
      const target = join(directory, `take-${take.idx}.mov`);
      if (take.path !== target) {
        try { await link(take.path, target); } catch (error) {
          if (error.code === 'EEXIST') { if ((await stat(target)).size !== take.bytes) throw new Error('evidence_conflict'); }
          else if (error.code === 'EXDEV') await copyFile(take.path, target, constants.COPYFILE_EXCL);
          else throw error;
        }
        this.db.prepare('UPDATE video_takes SET path=? WHERE session_id=? AND idx=?').run(target, sessionId, take.idx);
        await rm(take.path, {force: true});
      }
    }
    const device = this.devices.get(session.device_id);
    const record = JSON.stringify({...manifest, device: {id: session.device_id, name: device?.name ?? null, model: device?.model ?? null}, receivedAt: session.manifest_at}, null, 2);
    await writeFile(join(directory, 'session.json'), record, {mode: 0o600, flag: 'wx'}).catch((error) => { if (error.code !== 'EEXIST') throw error; });
    await rmdir(join(this.incoming, sessionId)).catch(() => {});
    const at = this.now();
    this.db.prepare('UPDATE video_sessions SET directory=?, filed_at=?, updated_at=? WHERE id=?').run(directory, at, at, sessionId);
  }

  async probe(path) {
    const {stdout} = await run(this.ffprobe, ['-v', 'error', '-show_entries', 'format=duration', '-of', 'csv=p=0', path], {timeout: 60_000, maxBuffer: 1024 * 1024});
    const seconds = Number(stdout.trim());
    if (!(seconds > 0)) throw new Error('no_duration');
    return seconds;
  }

  // The time lapse: every take in order, no sound, 720p on the short side, 30 a second, about a minute long. Each take is made on its
  // own so a long ffmpeg never holds more than one file, then joined without re-encoding. The poster is a frame from the middle.
  async makeDerived(sessionId) {
    const listed = new Set(JSON.parse(this.session(sessionId).manifest).takes.map(take => take.index));
    const takes = this.stored(sessionId).filter(take => listed.has(take.idx));
    const directory = join(this.derivedRoot, sessionId);
    await mkdir(directory, {recursive: true, mode: 0o700});
    // A crash mid-encode leaves its work folder; this pass starts from a clean one.
    for (const name of await readdir(directory)) if (name.startsWith('.work-')) await rm(join(directory, name), {recursive: true, force: true});
    const work = await mkdtemp(join(directory, '.work-'));
    try {
      const durations = [];
      for (const take of takes) durations.push(await this.probe(take.path));
      const total = durations.reduce((sum, seconds) => sum + seconds, 0), speed = speedFor(total);
      const segments = [];
      for (const [at, take] of takes.entries()) {
        const out = join(work, `segment-${at}.mp4`);
        const filter = `setpts=PTS/${speed.toFixed(4)},fps=30,scale=w='if(gt(iw,ih),1280,-2)':h='if(gt(iw,ih),-2,1280)'`;
        await run(this.ffmpeg, ['-nostdin', '-hide_banner', '-loglevel', 'error', ...(this.hwaccel ? ['-hwaccel', this.hwaccel] : []), '-i', take.path, '-an', '-vf', filter,
          '-c:v', this.encoder, '-b:v', '4M', '-pix_fmt', 'yuv420p', '-movflags', '+faststart', out], {timeout: Math.max(this.deriveTimeoutMs, durations[at] * 500), maxBuffer: 4 * 1024 * 1024});
        segments.push(out);
      }
      const lapse = join(work, 'timelapse.mp4');
      if (segments.length === 1) await rename(segments[0], lapse);
      else {
        const list = join(work, 'segments.txt');
        await writeFile(list, segments.map(path => `file '${path}'`).join('\n'));
        await run(this.ffmpeg, ['-nostdin', '-hide_banner', '-loglevel', 'error', '-f', 'concat', '-safe', '0', '-i', list, '-c', 'copy', '-movflags', '+faststart', lapse], {timeout: this.deriveTimeoutMs});
      }
      const poster = join(work, 'poster.jpg');
      await run(this.ffmpeg, ['-nostdin', '-hide_banner', '-loglevel', 'error', '-ss', (total / speed / 2).toFixed(3), '-i', lapse, '-frames:v', '1', '-q:v', '3', poster], {timeout: this.deriveTimeoutMs});
      for (const [from, name] of [[lapse, 'timelapse.mp4'], [poster, 'poster.jpg']]) {
        await chmod(from, 0o600);
        await rename(from, join(directory, name));
      }
    } finally { await rm(work, {recursive: true, force: true}); }
  }

  // Hands the filed, derived session to the capture ledger as one `video` row at `transcribed`: its title is known, so the
  // worker posts the root, the reply, and admits a turn only when the session has a note. The row's id is the session's.
  async queue(sessionId) {
    const session = this.session(sessionId), manifest = JSON.parse(session.manifest), device = this.devices.get(session.device_id);
    const path = join(session.directory, 'session.json'), bytes = await readFile(path);
    this.intake.store.insert({
      id: sessionId, kind: 'video', deviceName: device.name, deviceModel: device.model, capturedAt: manifest.startedAt, sha256: sha(bytes), mediaType: 'application/json', size: bytes.length,
      latitude: manifest.location?.latitude ?? null, longitude: manifest.location?.longitude ?? null, locationLabel: place(manifest.location), shortcutVersion: null,
      note: manifest.note, client: manifest.client ?? 'video-session', deviceId: session.device_id, state: 'transcribed', transcript: manifest.note ?? '',
      summary: sessionTitle(manifest),
    }, path);
    const at = this.now();
    this.db.prepare('UPDATE video_sessions SET queued_at=?, updated_at=? WHERE id=?').run(at, at, sessionId);
  }

  async advance(sessionId) {
    let step = 'file';
    try {
      if (!this.session(sessionId).filed_at) await this.file(sessionId);
      step = 'derive';
      if (!this.session(sessionId).derived_at) {
        await this.makeDerived(sessionId);
        this.db.prepare('UPDATE video_sessions SET derived_at=?, updated_at=? WHERE id=?').run(this.now(), this.now(), sessionId);
      }
      step = 'queue';
      await this.queue(sessionId);
      this.intake.drain();
    } catch (error) {
      const attempts = this.session(sessionId).attempts + 1, held = attempts >= this.maxAttempts;
      this.log({at: this.now(), event: 'video_derive_failed', sessionId, step, attempts, detail: String(error.stderr || error.message).trim().split('\n').pop().slice(0, 200)});
      this.db.prepare('UPDATE video_sessions SET attempts=?, updated_at=?, state=?, reason=? WHERE id=?').run(attempts, this.now(), held ? 'held' : 'complete', held ? `${step}_failed` : null, sessionId);
    }
  }

  // One pass over every complete session not yet queued, outside the capture worker so a long ffmpeg never delays a voice note.
  drain() {
    this.serial = this.serial.then(async () => {
      for (const {id} of this.db.prepare(`SELECT id FROM video_sessions WHERE state='complete' AND queued_at IS NULL ORDER BY created_at`).all()) await this.advance(id);
    }).catch(() => {});
    return this.serial;
  }

  idle() { return this.serial; }
}

// Removes spool files a crash left behind. Call once at startup, before listening.
export async function clearVideoSpool(dir) {
  await mkdir(dir, {recursive: true, mode: 0o700});
  await Promise.all((await readdir(dir)).filter(name => /^video-[0-9a-f-]{36}\.part$/.test(name)).map(name => rm(join(dir, name), {force: true})));
}

// Reads the body of a request, counting it, with no whole-request limit: only `idleMs` without a byte cuts it off.
async function receive(request, {limit, idleMs, onChunk}) {
  let received = 0, timer, idle = false;
  const arm = () => { timer = setTimeout(() => { idle = true; request.destroy(); }, idleMs); };
  arm();
  try {
    // Leaving the loop early (a refusal) must not destroy the connection: the answer still has to reach the device.
    for await (const chunk of request.iterator({destroyOnReturn: false})) {
      clearTimeout(timer);
      received += chunk.length;
      if (received > limit) throw reject(413, 'oversized');
      await onChunk(chunk, received);
      arm();
    }
  } catch (error) {
    if (error.status) throw error;
    if (idle) throw reject(408, 'idle_timeout');
    if (request.aborted || error.code === 'ECONNRESET') throw reject(499, 'aborted');
    throw error;
  } finally { clearTimeout(timer); }
  return received;
}

// The wire: a signed PUT of one take, and a signed PUT of the manifest. Authentication is the paired device's signature over the path
// it sent (`signedBase`, the private route's prefix included), checked from the headers before a byte of the body is read.
export function videoWriter(sessions, {devices, signedBase, idleMs = 60000, lingerMs = 5000, maxUploads = 2, log = (entry) => console.error(JSON.stringify(entry))}) {
  const receiving = new Set();
  let windowStart = 0, logged = 0;
  const quiet = () => { const now = Date.now(); if (now - windowStart >= 60000) { windowStart = now; logged = 0; } return ++logged > 10; };
  return async (request, response) => {
    const requestId = randomUUID(), started = Date.now(), url = request.url ?? '';
    const take = TAKE_ROUTE.exec(url), manifest = MANIFEST_ROUTE.exec(url);
    // An answer given while the body is still arriving closes the connection, but not at once: closing with bytes unread resets it, and
    // the reset can reach the device before the answer does. So the answer is written whole, what still arrives is discarded until the
    // device stops or `lingerMs` passes, and only then does the response end.
    let early = false;
    const close = () => { early = !request.destroyed; response.setHeader('connection', 'close'); response.once('finish', () => request.destroy()); };
    const answer = (status, value) => {
      if (!early) return send(response, status, value);
      const body = Buffer.from(JSON.stringify(value));
      response.writeHead(status, {...HEADERS, 'content-type': 'application/json; charset=utf-8', 'content-length': body.length});
      response.write(body);
      const end = () => { clearTimeout(timer); request.off('close', end); response.end(); };
      const timer = setTimeout(end, lingerMs);
      request.once('close', end).resume();
    };
    if (request.method !== 'PUT' || !(take || manifest)) { close(); return answer(404, {error: 'not_found'}); }
    const signedPath = signedBase + url.slice(DEVICE_VIDEO_PATH.length);
    let deviceId = null, received = 0, path, file, slot = null;
    const cleanup = async () => { await file?.close().catch(() => {}); file = undefined; if (path) await rm(path, {force: true}).catch(() => {}); };
    const fail = async (status, reason, extra = {}) => {
      await cleanup();
      if (!request.readableEnded) close();
      if (deviceId || !quiet()) log({at: new Date().toISOString(), event: 'video_rejected', requestId, status, reason, elapsedMs: Date.now() - started, receivedBytes: received, ...(deviceId ? {deviceId} : {})});
      answer(status, {error: reason, ...extra, requestId, message: MESSAGES[reason] ?? 'Not sent: bad request'});
    };
    try {
      const auth = devices.authenticate(request, {maxBytes: take ? sessions.maxTakeBytes : MAX_MANIFEST_BYTES, path: signedPath});
      deviceId = auth.device?.id ?? auth.deviceId ?? null;
      if (auth.reason) return await fail(auth.status, auth.reason);
      const sessionId = (take ?? manifest)[1];
      // A session belongs to the device that began it, and a repeat of a stored take is answered from the headers alone.
      const owner = sessions.session(sessionId);
      if (owner && owner.device_id !== deviceId) return await fail(409, 'session_conflict');
      if (take) {
        const index = Number(take[2]), known = sessions.take(sessionId, index);
        if (known) {
          close();
          return known.sha256 === auth.digest ? answer(200, {status: 'duplicate', bytes: known.bytes, sha256: known.sha256}) : answer(409, {error: 'take_conflict'});
        }
        if (owner && owner.state !== 'receiving') return await fail(409, 'session_complete');
        const key = `${deviceId}:${auth.digest}`;
        if (receiving.size >= maxUploads || receiving.has(key)) return await fail(429, 'busy');
        receiving.add(slot = key);
        const declared = Number(request.headers['content-length']);
        if (!await sessions.roomFor(Number.isFinite(declared) ? declared : 0)) return await fail(507, 'insufficient_storage');
        path = join(sessions.spoolDir, `video-${requestId}.part`);
        file = await open(path, 'wx', 0o600);
        const hash = createHash('sha256');
        let head = Buffer.alloc(0), type = null, checked = 0;
        received = await receive(request, {limit: sessions.maxTakeBytes, idleMs, onChunk: async (chunk, total) => {
          received = total;
          if (!type) {
            head = Buffer.concat([head, chunk.subarray(0, 12)]).subarray(0, 12);
            if (head.length >= 12 && !(type = movieType(head))) throw reject(415, 'unsupported_video');
          }
          if (total - checked >= 256 * 1024 * 1024) {
            checked = total;
            if (!await sessions.roomFor(0)) throw reject(507, 'insufficient_storage');
          }
          hash.update(chunk);
          await file.write(chunk);
        }});
        if (!type) return await fail(415, 'unsupported_video');
        await file.close(); file = undefined;
        if (hash.digest('hex') !== auth.digest) return await fail(400, 'body_mismatch');
        if (devices.get(deviceId)?.revoked_at) return await fail(401, 'revoked_device');
        const result = await sessions.storeTake({sessionId, index, deviceId, spool: path, bytes: received, sha256: auth.digest, mediaType: type.mediaType});
        const body = {bytes: received, sha256: auth.digest};
        // The spool file is gone before the device hears the answer.
        await cleanup();
        if (result.status === 'stored') { devices.touch(deviceId); return send(response, 201, {status: 'stored', ...body}); }
        if (result.status === 'duplicate') return send(response, 200, {status: 'duplicate', ...body});
        return await fail(409, result.status === 'conflict' ? 'take_conflict' : result.status);
      }
      if (!/^application\/json\s*(;|$)/i.test(request.headers['content-type'] ?? '')) return await fail(415, 'json_required');
      const chunks = [];
      received = await receive(request, {limit: MAX_MANIFEST_BYTES, idleMs, onChunk: (chunk) => { chunks.push(chunk); }});
      const body = Buffer.concat(chunks);
      if (sha(body) !== auth.digest) return await fail(400, 'body_mismatch');
      if (devices.get(deviceId)?.revoked_at) return await fail(401, 'revoked_device');
      let value;
      try { value = JSON.parse(body.toString('utf8')); } catch { return await fail(400, 'invalid_manifest', {reason: 'json'}); }
      const result = sessions.submit({sessionId, deviceId, manifest: parseManifest(value, sessionId)});
      if (result.complete) {
        // The answer is final only once the takes are filed; a crash before this leaves the session for the next pass to finish.
        await sessions.file(sessionId);
        devices.touch(deviceId);
        sessions.drain();
      }
      return send(response, result.status, result.body);
    } catch (error) {
      return error.status ? await fail(error.status, error.message, error.reason ? {reason: error.reason} : {}) : await fail(503, 'unavailable');
    } finally {
      if (slot) receiving.delete(slot);
      await cleanup();
    }
  };
}

// Serves a stored file under its recorded type with byte ranges, for a media player.
function serve(request, response, {path, size, type, name}) {
  const range = /^bytes=(\d*)-(\d*)$/.exec(request.headers.range ?? '');
  let start = 0, end = size - 1;
  if (range) {
    start = range[1] ? Number(range[1]) : Math.max(0, size - Number(range[2]));
    end = range[1] && range[2] ? Math.min(Number(range[2]), end) : end;
    if (start > end || start >= size) { response.writeHead(416, {...HEADERS, 'content-range': `bytes */${size}`}); return response.end(); }
  }
  response.writeHead(range ? 206 : 200, {...HEADERS, 'content-type': type, 'accept-ranges': 'bytes', 'content-length': end - start + 1,
    'content-disposition': `inline; filename="${name}"`, ...(range ? {'content-range': `bytes ${start}-${end}/${size}`} : {})});
  createReadStream(path, {start, end}).pipe(response);
}

const escapeHtml = (value) => String(value).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
const STYLE = `:root{color-scheme:light dark;font:16px/1.5 system-ui,sans-serif}body{margin:0 auto;max-width:56rem;padding:1.5rem 1rem}
video,img{display:block;width:100%;max-height:80vh;background:#000;border-radius:.5rem}h1{font-size:1.5rem;margin:0 0 .25rem}h2{font-size:1rem;margin:1.5rem 0 .5rem}
p,li{margin:.25rem 0}.facts{opacity:.75}.note{white-space:pre-wrap}ul{padding-left:1.25rem}`;
// A page with no script and one inline style, allowed by its hash, so nothing the page shows can run anything.
const PAGE_POLICY = `default-src 'none'; media-src 'self'; img-src 'self'; style-src 'sha256-${createHash('sha256').update(STYLE).digest('base64')}'; form-action 'none'; base-uri 'none'; frame-ancestors 'none'`;

// The session page: the time lapse, each take, and the session's facts. Plain HTML; light and dark follow the viewer.
export function sessionPage(db, sessionId, {timeZone = 'UTC'} = {}) {
  const session = sessionRow(db, sessionId), manifest = JSON.parse(session.manifest), files = new Map(stored(db, sessionId).map(take => [take.idx, take]));
  const when = new Intl.DateTimeFormat('en-US', {dateStyle: 'full', timeStyle: 'short', timeZone}).format(new Date(manifest.startedAt));
  const where = place(manifest.location);
  const title = sessionTitle(manifest);
  const lapse = session.derived_at ? `<video controls preload="metadata" poster="poster.jpg" src="timelapse.mp4"></video>` : '<p>The time lapse is still being made.</p>';
  const takes = manifest.takes.map(take => `<h2>Take ${take.index}</h2><video controls preload="none" src="take/${take.index}"></video>
<p class="facts">${escapeHtml(formatDuration(take.durationSeconds))} · ${escapeHtml(formatBytes(files.get(take.index)?.bytes ?? take.bytes))}</p>`).join('\n');
  const gaps = videoFacts(db, sessionId).slice(1);
  return `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><meta name="color-scheme" content="light dark">
<title>${escapeHtml(title)}</title><style>${STYLE}</style></head>
<body><h1>${escapeHtml(title)}</h1>
<p class="facts">${escapeHtml(when)}${where ? ` · ${escapeHtml(where)}` : ''}</p>
${manifest.note ? `<p class="note">${escapeHtml(manifest.note)}</p>` : ''}
${lapse}
${gaps.length ? `<ul>${gaps.map(line => `<li>${escapeHtml(line)}</li>`).join('')}</ul>` : ''}
${takes}
</body></html>
`;
}

// The read-back, with no signature: behind the private domain's boundary only, like /audio and /item.
export function videoReader(sessions, {timeZone} = {}) {
  return async (request, response) => {
    const [, id, tail] = (request.method === 'GET' && READ_ROUTE.exec(request.url ?? '')) || [];
    const session = id && sessions.session(id);
    if (!session?.filed_at) return send(response, 404, {error: 'not_found'});
    if (tail === undefined) { response.writeHead(308, {...HEADERS, location: `${id}/`}); return response.end(); }
    if (tail === '/') {
      response.writeHead(200, {...HEADERS, 'content-type': 'text/html; charset=utf-8', 'content-security-policy': PAGE_POLICY, 'x-frame-options': 'DENY'});
      return response.end(sessionPage(sessions.db, id, {timeZone}));
    }
    const take = /^\/take\/(\d+)$/.exec(tail);
    const file = take ? sessions.take(id, Number(take[1])) : session.derived_at && {path: join(sessions.derivedRoot, id, tail.slice(1)),
      media_type: tail === '/poster.jpg' ? 'image/jpeg' : 'video/mp4'};
    if (!file || (take && !JSON.parse(session.manifest).takes.some(listed => listed.index === file.idx))) return send(response, 404, {error: 'not_found'});
    const size = await stat(file.path).then(info => info.size, () => null);
    if (size == null) return send(response, 404, {error: 'not_found'});
    return serve(request, response, {path: file.path, size, type: file.media_type, name: take ? `${id}-take-${take[1]}.mov` : tail.slice(1)});
  };
}

// Both halves behind one door, for the originals listener to mount.
export function videoHandler(sessions, options) {
  const write = videoWriter(sessions, options), read = videoReader(sessions, {timeZone: sessions.timeZone});
  return (request, response) => (request.url.startsWith('/device/video') ? write(request, response) : read(request, response));
}
