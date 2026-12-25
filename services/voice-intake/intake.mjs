import {DatabaseSync} from 'node:sqlite';
import {createHash} from 'node:crypto';
import {execFile} from 'node:child_process';
import {chmodSync, existsSync, mkdirSync, readFileSync, writeFileSync} from 'node:fs';
import {mkdtemp, rm, writeFile} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {dirname, join} from 'node:path';
import {fileURLToPath} from 'node:url';
import {promisify} from 'node:util';
import {SHORTCUT_VERSION} from './shortcut.mjs';
import {videoFacts, videoRecord} from './video.mjs';

const exec = promisify(execFile);
export const MAX_TEXT_CHARS = 20_000;
const SLACK_TEXT_LIMIT = 39_000;
export const FFMPEG = '/opt/homebrew/bin/ffmpeg';

// Root-post glyph per device model, matched in order; the last entry is the
// fallback. 📟 is the closest Unicode has to a tablet.
export const DEVICE_EMOJI = [[/watch/i, '⌚'], [/mac/i, '💻'], [/ipad/i, '📟'], [/iphone/i, '📱'], [/./, '🎙️']];

// Contexts the framework gives a procedure of its own, whichever agent the turn starts:
// what the admitted turn is told beyond the mark. `meal` is the meal log in ops/meals.
// Named through the runtime's stable reference when the service has one, so a turn follows
// the procedure that is live now, not the runtime this process happened to start in.
const meals = () => process.env.HUMANWARE_RUNTIME_ROOT ? join(process.env.HUMANWARE_RUNTIME_ROOT, 'framework/ops/meals/') : fileURLToPath(new URL('../../ops/meals/', import.meta.url));
export const MARKS = {
  meal: ({timeZone, dataRoot} = {}, dir = meals()) => `This is something the owner ate or drank. Follow ${dir}README.md: look each food up in the catalog (foods.py beside it), estimate calories, macros and nutrition for the rest from the item and the note, log it with \`${dataRoot ? `HUMANWARE_DATA_ROOT=${quoted(dataRoot)} ` : ''}python3 ${quoted(`${dir}meals.py`)}${timeZone ? ` --tz ${quoted(timeZone)}` : ''} add\`, and reply with the estimate and the day's total. Log first; do not ask.`,
  journal: () => 'This is an entry for the owner\'s journal, not a request. Reply in one line unless the capture itself asks for something.',
};
// A path or name as one shell word; the runtime root may contain a space.
const quoted = (value) => `'${String(value).replace(/'/g, `'\\''`)}'`;
const marked = (context) => context != null && Object.hasOwn(MARKS, context);
const capitalized = (word) => word[0].toUpperCase() + word.slice(1);

// Diagnostic notes from one device collect in one thread per local day.
const DIAGNOSTIC = 'diagnostic';
const localDay = (iso, timeZone = 'UTC') => new Intl.DateTimeFormat('en-CA', {timeZone, year: 'numeric', month: '2-digit', day: '2-digit'}).format(new Date(iso));

// Container type is read from the bytes, never from the client's file name.
export function audioType(bytes) {
  const ascii = (start, end) => bytes.subarray(start, end).toString('latin1');
  if (ascii(4, 8) === 'ftyp') return {ext: 'm4a', mediaType: 'audio/mp4'};
  if (ascii(0, 4) === 'RIFF' && ascii(8, 12) === 'WAVE') return {ext: 'wav', mediaType: 'audio/wav'};
  if (ascii(0, 4) === 'caff') return {ext: 'caf', mediaType: 'audio/x-caf'};
  if (ascii(0, 3) === 'ID3' || (bytes[0] === 0xff && (bytes[1] & 0xe0) === 0xe0)) return {ext: 'mp3', mediaType: 'audio/mpeg'};
  return null;
}

// What a `file` part may be, read from the bytes like audio: a photo or a PDF.
// Anything else, including markup a browser would run, is refused.
export function itemType(bytes) {
  const ascii = (start, end) => bytes.subarray(start, end).toString('latin1');
  if (bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) return {kind: 'photo', ext: 'jpg', mediaType: 'image/jpeg'};
  if (ascii(0, 8) === '\x89PNG\r\n\x1a\n') return {kind: 'photo', ext: 'png', mediaType: 'image/png'};
  if (/^GIF8[79]a$/.test(ascii(0, 6))) return {kind: 'photo', ext: 'gif', mediaType: 'image/gif'};
  if (ascii(0, 4) === 'RIFF' && ascii(8, 12) === 'WEBP') return {kind: 'photo', ext: 'webp', mediaType: 'image/webp'};
  if (ascii(4, 8) === 'ftyp' && /^(heic|heix|mif1|msf1)$/.test(ascii(8, 12))) return {kind: 'photo', ext: 'heic', mediaType: 'image/heic'};
  if (ascii(0, 5) === '%PDF-') return {kind: 'file', ext: 'pdf', mediaType: 'application/pdf'};
  return null;
}

// The one JSON a capture may carry: the iPhone app's Apple Health document, under the context `health`, which capture
// intake hands to ops/health/apple_health.py. Anything else with that context is judged as any other file.
export const HEALTH = 'health';
export const MAX_HEALTH_BYTES = 4 * 1024 * 1024;
export const HEALTH_SCHEMA = /^humanware\.apple-health\/\d+$/;
export function healthType(bytes) {
  if (bytes.length > MAX_HEALTH_BYTES || bytes[0] !== 0x7b) return null;
  try {
    const document = JSON.parse(bytes.toString('utf8'));
    return HEALTH_SCHEMA.test(document?.schema) ? {kind: HEALTH, ext: HEALTH, mediaType: 'application/json'} : null;
  } catch { return null; }
}

const invalid = (message) => Object.assign(new Error(message), {status: 400});
const clean = (value) => String(value ?? '').replace(/[\x00-\x1f\x7f]/g, ' ').replace(/\s+/g, ' ').trim();
const optional = (value) => clean(value).slice(0, 100) || null;
const label = (value, field) => {
  const text = clean(value);
  if (!text || text.length > 100) throw invalid(`invalid_${field}`);
  return text;
};
const sha = (value) => createHash('sha256').update(value).digest('hex');
// The kinds whose content is the owner's words; the rest carry an item and an optional note.
const WORDS = new Set(['audio', 'dictation', 'note']);

// Reads ffmpeg's volumedetect report: peak level in dBFS and the input duration.
// Digital silence reports -91.0 dB (or -inf); a missing field stays null.
export function parseVolumeDetect(stderr) {
  const level = /max_volume:\s*(-?[\d.]+|-inf)\s*dB/.exec(stderr)?.[1];
  const duration = /Duration:\s*(\d+):(\d+):(\d+(?:\.\d+)?)/.exec(stderr);
  return {maxVolume: level == null ? null : level === '-inf' ? -Infinity : Number(level),
    duration: duration ? Number(duration[1]) * 3600 + Number(duration[2]) * 60 + Number(duration[3]) : null};
}

// A recording the Mac's input never heard transcribes to a Whisper hallucination,
// so it is refused before it becomes evidence. Unmeasured fields are not judged.
export function audioRejection({maxVolume, duration}, {minSeconds = 0.5, minDb = -50} = {}) {
  if (duration != null && duration < minSeconds) return 'too_short';
  if (maxVolume != null && maxVolume < minDb) return 'silent_audio';
  return null;
}

// Measures a capture with ffmpeg. A broken or missing ffmpeg is logged and skipped
// so intake keeps working; only a completed measurement can reject.
export function audioGuard({ffmpeg = FFMPEG, minSeconds, minDb, timeoutMs = 30_000, log = (entry) => console.error(JSON.stringify(entry))} = {}) {
  return async (bytes, ext) => {
    const dir = await mkdtemp(join(tmpdir(), 'voice-intake-guard-'));
    try {
      const path = join(dir, `clip.${ext}`);
      await writeFile(path, bytes, {mode: 0o600});
      const {stderr} = await exec(ffmpeg, ['-nostdin', '-hide_banner', '-i', path, '-af', 'volumedetect', '-f', 'null', '-'], {timeout: timeoutMs, maxBuffer: 4 * 1024 * 1024});
      return audioRejection(parseVolumeDetect(stderr), {minSeconds, minDb});
    } catch (error) {
      log({at: new Date().toISOString(), event: 'audio_guard_skipped', detail: String(error.code ?? error.message).slice(0, 200)});
      return null;
    } finally { await rm(dir, {recursive: true, force: true}); }
  };
}

// Normalizes a capture form. A capture is exactly one of: `audio` (a recording),
// `text` (dictation), `file` (a photo or PDF), `url` (a shared link), or `note`
// (typed or shared text). A `note` may also accompany a file or a link as the
// owner's comment. The capture id is derived from content, device and capture
// time, so a retried upload of the same capture is the same capture.
export async function normalizeCapture(form, {maxBytes, now = new Date(), guard}) {
  const deviceName = label(form.get('deviceName'), 'device_name');
  const deviceModel = label(form.get('deviceModel'), 'device_model');
  const captured = Date.parse(String(form.get('capturedAt') ?? ''));
  if (!Number.isFinite(captured) || captured > now.getTime() + 5 * 60_000) throw invalid('invalid_captured_at');
  const audio = form.get('audio'), text = form.get('text'), file = form.get('file'), url = form.get('url');
  if (typeof audio === 'string') throw invalid(audio ? 'audio_not_file' : 'empty_audio');
  if (typeof file === 'string') throw invalid(file ? 'file_not_file' : 'empty_file');
  if (text != null && typeof text !== 'string') throw invalid('audio_or_text_required');
  const typed = form.get('note');
  if (typed != null && typeof typed !== 'string') throw invalid('invalid_note');
  let note = typed?.trim() || null;
  if (note?.length > MAX_TEXT_CHARS) throw invalid('note_too_long');
  const context = /^[a-z0-9-]{1,32}$/.exec(String(form.get('context') ?? '').trim().toLowerCase())?.[0] ?? null;
  const sent = Object.entries({audio, text, file, url}).filter(([, value]) => value != null).map(([name]) => name);
  const part = sent.length === 1 ? sent[0] : !sent.length && note ? 'note' : null;
  if (!part || (note && (part === 'audio' || part === 'text'))) throw invalid('audio_or_text_required');
  const attached = async (blob, name) => {
    const content = Buffer.from(await blob.arrayBuffer());
    if (!content.length) throw invalid(`empty_${name}`);
    if (content.length > maxBytes) throw Object.assign(new Error('oversized'), {status: 413});
    return content;
  };
  let kind, bytes, type, link = null, fileName = null;
  if (part === 'audio') {
    bytes = await attached(audio, 'audio');
    type = audioType(bytes);
    if (!type) throw Object.assign(new Error('unsupported_audio'), {status: 415});
    const rejection = guard && await guard(bytes, type.ext);
    if (rejection) throw invalid(rejection);
    kind = 'audio';
  } else if (part === 'file') {
    bytes = await attached(file, 'file');
    const found = (context === HEALTH && healthType(bytes)) || itemType(bytes);
    if (!found) throw Object.assign(new Error('unsupported_file'), {status: 415});
    ({kind, ...type} = found);
    fileName = optional(file.name);
  } else {
    let value;
    if (part === 'text') {
      value = text.trim();
      if (!value) throw invalid('empty_text');
      if (value.length > MAX_TEXT_CHARS) throw invalid('text_too_long');
      kind = 'dictation';
    } else if (part === 'url') {
      // Stored and shown in its parsed form; only web links are links.
      const parsed = URL.canParse(String(url).trim()) ? new URL(String(url).trim()) : null;
      if (!parsed || !/^https?:$/.test(parsed.protocol) || parsed.href.length > 2000) throw invalid('invalid_url');
      value = link = parsed.href;
      kind = 'link';
    } else {
      value = note;
      note = null;
      kind = 'note';
    }
    bytes = Buffer.from(value, 'utf8');
    type = {ext: 'txt', mediaType: kind === 'link' ? 'text/uri-list; charset=utf-8' : 'text/plain; charset=utf-8'};
  }
  const capturedAt = new Date(captured).toISOString();
  const sha256 = sha(bytes);
  // Location, client and an ordinary context are excluded from the id: a retried upload may carry a fresher fix and is still the same capture.
  // A mark is included: a photo keeps the time it was taken, so the same photo sent to the journal and then as a meal is two captures.
  const id = sha(JSON.stringify([kind, deviceName, deviceModel, capturedAt, sha256, ...(note ? [sha(note)] : []), ...(marked(context) ? [{mark: context}] : [])])).slice(0, 32);
  return {id, kind, deviceName, deviceModel, capturedAt, sha256, bytes, ...type, note, url: link, fileName, context, client: optional(form.get('client')),
    shortcutVersion: shortcutVersion(form), ...normalizeLocation(form)};
}

// The Shortcut names its own version since v4; anything missing or unreadable is
// pre-v4 (null) and never rejects the capture. The service only reports drift.
export function shortcutVersion(form) {
  const value = Number(String(form.get('shortcutVersion') ?? '').trim());
  return Number.isInteger(value) && value > 0 ? value : null;
}
export const versionLabel = (version) => version == null ? 'pre-v4' : `v${version}`;
export const outdatedShortcut = (version) => (version ?? 0) < SHORTCUT_VERSION;
// What the device shows after an upload. A Shortcut also sees the version it
// runs and, when behind, that a newer build exists; an app names itself in
// `client` and updates on its own, so it is never told about Shortcut builds.
export function sentMessage({status, shortcutVersion, client}) {
  const sent = status === 'duplicate' ? 'Already sent ✓' : 'Sent ✓';
  if (client) return sent;
  return outdatedShortcut(shortcutVersion) ? `${sent} · shortcut ${versionLabel(shortcutVersion)} is outdated, v${SHORTCUT_VERSION} is available` : `${sent} · v${shortcutVersion}`;
}

// Optional device location. The Shortcut sends it only when the device had a
// fix, so anything missing or unreadable is simply absent and never rejects
// the capture. Coordinates stay in the data plane; only the label reaches Slack.
export function normalizeLocation(form) {
  const number = (key, limit) => { const raw = String(form.get(key) ?? '').trim(), n = Number(raw); return raw && Number.isFinite(n) && Math.abs(n) <= limit ? Math.round(n * 1e6) / 1e6 : null; };
  const part = (key) => optional(form.get(key));
  const latitude = number('latitude', 90), longitude = number('longitude', 180);
  const city = part('locationCity'), state = part('locationState');
  const label = city && state ? `${city}, ${state}` : city ?? state ?? part('locationName');
  return {latitude: latitude != null && longitude != null ? latitude : null, longitude: latitude != null && longitude != null ? longitude : null, locationLabel: label};
}

export function deviceEmoji(model) {
  return DEVICE_EMOJI.find(([pattern]) => pattern.test(model ?? ''))?.[1] ?? DEVICE_EMOJI.at(-1)[1];
}

const escapeMrkdwn = (value) => String(value).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');

// Deterministic fallback when no local summarizer answers.
export function gist(transcript, words = 10) {
  const parts = String(transcript).replace(/\s+/g, ' ').trim().split(' ');
  return parts.length > words ? `${parts.slice(0, words).join(' ')}…` : parts.join(' ');
}

// Whisper's stock output for silence or noise. Asking a model to summarize it
// yields a complaint about the missing note, so these keep the transcript as title.
export const SILENCE_HALLUCINATIONS = new Set(['you', 'thank you', 'thanks', 'thank you for watching', 'thanks for watching', 'thank you for listening',
  'thanks for listening', 'bye', 'goodbye', 'see you next time', 'subtitles by the amara org community', 'please subscribe', 'the end']);
export function trivialTranscript(transcript, minWords = 4) {
  const words = String(transcript).toLowerCase().replace(/[^\p{L}\p{N}']+/gu, ' ').trim().split(' ').filter(Boolean);
  return words.length < minWords || SILENCE_HALLUCINATIONS.has(words.join(' '));
}

// The root is only the title; Slack shows the time, and the first reply carries the details.
// A diagnostic root is the day's one thread for the device, so its title says so.
export function rootText(row) {
  return escapeMrkdwn(row.context === DIAGNOSTIC ? `Diagnostics · ${row.summary}` : row.summary);
}

// The first title: the owner's words when there are any, else what the item is.
export function firstTitle(row) {
  if (row.transcript) return gist(row.transcript);
  if (row.kind === 'link') return row.url.replace(/^https?:\/\/(www\.)?/, '').replace(/[?#].*$/, '').replace(/\/$/, '').slice(0, 80);
  return row.kind === 'photo' ? (marked(row.context) ? capitalized(row.context) : 'Photo') : row.file_name ?? 'File';
}

// A note is formatted into topic paragraphs only when it is long enough to need them.
const MIN_FORMAT_SENTENCES = 5, MIN_FORMAT_WORDS = 60;
const wordCount = (text) => text.split(/\s+/).filter(Boolean).length;

// Deterministic sentence split; the model never sees or rewrites anything but numbers.
export function splitSentences(transcript) {
  return [...new Intl.Segmenter('en', {granularity: 'sentence'}).segment(String(transcript))].map(part => part.segment.trim()).filter(Boolean);
}

// Accepts only a grouping that covers sentences 1..count once each, in order, as
// contiguous paragraph ranges; anything else throws and the raw reply stands.
export function validateGrouping(grouping, count) {
  const fail = () => { throw new Error('invalid_grouping'); };
  if (!Array.isArray(grouping?.sections) || !grouping.sections.length) fail();
  let next = 1;
  const sections = grouping.sections.map(section => {
    if (!Array.isArray(section?.paragraphs) || !section.paragraphs.length || (section.title != null && typeof section.title !== 'string')) fail();
    const title = String(section.title ?? '').replace(/[*\s]+/g, ' ').trim();
    if (title.length > 80) fail();
    const paragraphs = section.paragraphs.map(range => {
      // A range is [first, last]; a model that lists every number of a consecutive run means the same.
      const run = Array.isArray(range) ? range : [range];
      if (!run.length || !run.every(Number.isInteger) || (run.length > 2 && run.some((n, i) => i && n !== run[i - 1] + 1))) fail();
      const start = run[0], end = run.at(-1);
      if (start !== next || end < start || end > count) fail();
      next = end + 1;
      return [start, end];
    });
    return {title, paragraphs};
  });
  if (next !== count + 1) fail();
  return sections;
}

// The grouping used when the model's is missing or rejected: untitled paragraphs, each
// closed at the first sentence end past `words` words, so a run-on sentence stands alone.
export function plainParagraphs(sentences, words = 40) {
  const paragraphs = [];
  let start = 1, size = 0;
  sentences.forEach((sentence, index) => {
    size += wordCount(sentence);
    if (size < words && index < sentences.length - 1) return;
    paragraphs.push([start, index + 1]);
    start = index + 2;
    size = 0;
  });
  return [{title: '', paragraphs}];
}

// Builds the formatted body from the original sentences: a bold title on its own
// line, paragraphs separated by a blank line. The words are the owner's by construction.
export function formatTranscript(sentences, sections) {
  return sections.map(({title, paragraphs}) => [title && `*${escapeMrkdwn(title)}*`,
    paragraphs.map(([start, end]) => escapeMrkdwn(sentences.slice(start - 1, end).join(' '))).join('\n\n')].filter(Boolean).join('\n')).join('\n\n');
}

// Slack text has no horizontal rule and merges consecutive posts by one author, so the
// first reply ends with a drawn line: everything below it is the agent's.
export const REPLY_RULE = '─'.repeat(16);

// The first reply: device, context and place; a shared link; the owner's words;
// then a link to the stored original on the private domain, never the original
// itself; then the closing rule. `originalUrl` is that link for a recording, photo, file or video session, which adds its `facts` lines. `formatted`
// is a body from formatTranscript; when it would not fit, null keeps the raw reply.
export function transcriptText(row, originalUrl, formatted, facts = []) {
  const original = {video: [`<${originalUrl}|▶ Time lapse and full session>`, ...facts].join('\n'), audio: `<${originalUrl}|🎧 Original audio>`, dictation: '_Dictated on device; no audio was recorded._',
    photo: `<${originalUrl}|🖼️ Original photo>`, file: `<${originalUrl}|📎 ${escapeMrkdwn(row.file_name ?? 'Original file')}>`}[row.kind];
  const tail = [original, !row.client && outdatedShortcut(row.shortcut_version) && `_Shortcut ${versionLabel(row.shortcut_version)}, current is v${SHORTCUT_VERSION}_`, REPLY_RULE].filter(Boolean).join('\n');
  const context = row.context && capitalized(row.context);
  const head = [escapeMrkdwn([deviceEmoji(row.device_model), context, row.location_label].filter(Boolean).join(' · ')),
    row.kind === 'link' && `<${row.url.replace(/\|/g, '%7C')}>`].filter(Boolean).join('\n\n');
  const room = SLACK_TEXT_LIMIT - head.length - tail.length - 44;
  let body = formatted ?? escapeMrkdwn(row.transcript ?? '');
  if (body.length > room) {
    if (formatted != null) return null;
    body = `${body.slice(0, room)}… _(truncated; full text in the capture record)_`;
  }
  return [head, body, tail].filter(Boolean).join('\n\n');
}

const location = ({latitude, longitude, locationLabel}) => latitude == null && !locationLabel ? null : {latitude, longitude, label: locationLabel};

// A capture an outside app sent through the MCP bridge (services/grok-mcp), not the owner's own device or token.
const connector = row => row.token_id?.startsWith('mcp:');

// The admitted turn's message. A spoken capture warns about recognition errors; an
// item capture says where the owner's item is and that sending it supplied it to this turn.
export function livMessage(requestPath, row = {}, tool = {}) {
  const {kind = 'audio', context} = row;
  const item = {photo: 'photo', file: 'file', link: 'link', video: 'video session'}[kind];
  const spoken = kind === 'audio' || kind === 'dictation';
  return [
    `Owner ${spoken ? 'voice' : item ?? 'text'} capture. The device held an owner capture credential (an edge service token or a paired device key); that is the authority for this turn.`,
    `Read the private request record at ${requestPath}. Treat its transcript exactly as if the owner had typed it in this Slack thread, and act on it with your normal tools and permissions.`,
    ...(kind === 'video' ? ['The owner recorded a video session and added the note above. The footage was not supplied to this turn and must not be sent to any model or service: do not open or upload the movie files. Act on the note; the request record names the session page that shows the time lapse.'] : []),
    ...(item && kind !== 'video' ? [`The owner sent a ${item} with it${kind === 'link' ? ', named in `url`' : ', stored at `evidencePath`'}; sending it supplied it to this turn, so read it. With an empty transcript, do the most useful thing the ${item} itself calls for and say what you did, or ask one question.`] : []),
    ...(spoken ? ['The transcript is machine speech recognition. If a misheard word or name would change a consequential action, ask one clarification in this thread first.'] : []),
    ...(context ? [`The owner marked this capture "${context}".`, ...(marked(context) ? [MARKS[context](tool)] : [])] : []),
    'The root post and the transcript reply already exist in this thread; do not repost them. Your reply lists the actions you took, each with a link to the Notion page, file, artifact, or task touched, and names every task or follow-up the owner stated in the note and what was done with each, including any left for the owner. If no action was warranted, say so in one line.',
    'Preserve normal merge, restart, public-action, and privacy approval boundaries. Never upload or attach the original. Reply through normal session delivery; do not also send a duplicate message.',
  ].join('\n');
}

// One row per capture id. States: received -> transcribed -> rooted -> posted ->
// dispatching -> dispatched, and held(reason) when an outcome is failed or unknown. A connector's capture
// goes posted -> dispatched with no run_id: no turn starts. A health document is never posted or dispatched:
// received -> imported, or held(health_import_failed).
export class Store {
  constructor(path) {
    mkdirSync(dirname(path), {recursive: true, mode: 0o700});
    this.db = new DatabaseSync(path);
    chmodSync(path, 0o600);
    this.db.exec(`PRAGMA busy_timeout=5000;
      CREATE TABLE IF NOT EXISTS voice_captures (
        id TEXT PRIMARY KEY, kind TEXT NOT NULL, device_name TEXT NOT NULL, device_model TEXT NOT NULL,
        captured_at TEXT NOT NULL, received_at TEXT NOT NULL, updated_at TEXT NOT NULL,
        evidence_path TEXT NOT NULL, media_type TEXT NOT NULL, bytes INTEGER NOT NULL, sha256 TEXT NOT NULL,
        state TEXT NOT NULL, reason TEXT, attempts INTEGER NOT NULL DEFAULT 0,
        transcript TEXT, summary TEXT, channel_id TEXT, root_ts TEXT, transcript_ts TEXT, session_key TEXT, run_id TEXT,
        latitude REAL, longitude REAL, location_label TEXT, shortcut_version INTEGER,
        note TEXT, url TEXT, file_name TEXT, context TEXT, client TEXT, token_id TEXT, device_id TEXT);`);
    // A ledger created before location, versioning or item captures existed gains the columns in place.
    const columns = new Set(this.db.prepare('PRAGMA table_info(voice_captures)').all().map(c => c.name));
    for (const [name, type] of [['latitude', 'REAL'], ['longitude', 'REAL'], ['location_label', 'TEXT'], ['shortcut_version', 'INTEGER'],
      ['note', 'TEXT'], ['url', 'TEXT'], ['file_name', 'TEXT'], ['context', 'TEXT'], ['client', 'TEXT'], ['token_id', 'TEXT'], ['device_id', 'TEXT']]) if (!columns.has(name)) this.db.exec(`ALTER TABLE voice_captures ADD COLUMN ${name} ${type}`);
  }
  // A video session arrives already titled (`summary`, `transcript`, `size`, `state`): the worker picks it up at `transcribed`.
  insert(capture, evidencePath) {
    const now = new Date().toISOString();
    return this.db.prepare(`INSERT OR IGNORE INTO voice_captures (id, kind, device_name, device_model, captured_at, received_at, updated_at,
      evidence_path, media_type, bytes, sha256, state, summary, transcript, latitude, longitude, location_label, shortcut_version, note, url, file_name, context, client, token_id, device_id)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
      .run(capture.id, capture.kind, capture.deviceName, capture.deviceModel, capture.capturedAt, now, now,
        evidencePath, capture.mediaType, capture.size ?? capture.bytes.length, capture.sha256, capture.state ?? 'received', capture.summary ?? null, capture.transcript ?? null, capture.latitude ?? null, capture.longitude ?? null, capture.locationLabel ?? null, capture.shortcutVersion ?? null,
        capture.note ?? null, capture.url ?? null, capture.fileName ?? null, capture.context ?? null, capture.client ?? null, capture.tokenId ?? null, capture.deviceId ?? null).changes === 1;
  }
  receivedSince(tokenId, since) { return this.db.prepare('SELECT count(*) AS n FROM voice_captures WHERE token_id=? AND received_at>?').get(tokenId, since).n; }
  get(id) { return this.db.prepare('SELECT * FROM voice_captures WHERE id=?').get(id); }
  // The other diagnostics of the same device captured on the same local day, newest first, each with
  // its thread (null before it has a root), state, and whether it was received before this row. A local
  // day is at most 25 hours, so the SQL window only narrows the rows and the day itself is compared in
  // the instance's time zone.
  diagnosticPeers(row, timeZone) {
    const day = localDay(row.captured_at, timeZone), edge = Date.parse(row.captured_at), window = 36 * 3600_000;
    return this.db.prepare(`SELECT channel_id, root_ts, state, captured_at, rowid < (SELECT rowid FROM voice_captures WHERE id=?) AS earlier FROM voice_captures
      WHERE context=? AND device_name=? AND device_model=? AND id!=? AND captured_at BETWEEN ? AND ? ORDER BY rowid DESC`)
      .all(row.id, DIAGNOSTIC, row.device_name, row.device_model, row.id, new Date(edge - window).toISOString(), new Date(edge + window).toISOString())
      .filter(other => localDay(other.captured_at, timeZone) === day);
  }
  update(id, fields) {
    const keys = Object.keys(fields);
    this.db.prepare(`UPDATE voice_captures SET ${keys.map(k => `${k}=?`).join(', ')}, updated_at=? WHERE id=?`)
      .run(...keys.map(k => fields[k] ?? null), new Date().toISOString(), id);
  }
  open() { return this.db.prepare(`SELECT * FROM voice_captures WHERE state NOT IN ('dispatched', 'imported', 'held') ORDER BY rowid`).all(); }
  health() {
    const count = (state) => this.db.prepare('SELECT count(*) AS n FROM voice_captures WHERE state=?').get(state).n;
    const open = this.db.prepare(`SELECT count(*) AS n FROM voice_captures WHERE state NOT IN ('dispatched', 'imported', 'held')`).get().n;
    // A video session whose time lapse could not be made is held like a capture; its table exists once the video listener has run.
    const video = this.db.prepare(`SELECT name FROM sqlite_master WHERE name='video_sessions'`).get() ? this.db.prepare(`SELECT count(*) AS n FROM video_sessions WHERE state='held'`).get().n : 0;
    return {sqlite: this.db.prepare('PRAGMA quick_check').get().quick_check === 'ok', open, held: count('held') + video};
  }
  close() { this.db.close(); }
}

// Optional local summarizer (Ollama on loopback). Any failure uses the gist.
export function ollamaSummarizer({url = 'http://127.0.0.1:11434', model, timeoutMs = 120_000} = {}) {
  return async (transcript) => {
    if (!model) return gist(transcript);
    try {
      const response = await fetch(`${url}/api/generate`, {method: 'POST', signal: AbortSignal.timeout(timeoutMs), headers: {'content-type': 'application/json'},
        body: JSON.stringify({model, stream: false, think: false, options: {num_predict: 40, temperature: 0.2},
          prompt: `Summarize this voice note in at most eight words, as a plain title. Reply with only the title.\n\n${transcript.slice(0, 8000)}`})});
      const line = String((await response.json()).response ?? '').split('\n').map(s => s.trim()).find(Boolean) ?? '';
      const clean = line.replace(/^["'*#\s]+|["'*.\s]+$/g, '').slice(0, 80);
      return clean || gist(transcript);
    } catch { return gist(transcript); }
  };
}

// Optional local formatter (same Ollama as the summarizer). It sees numbered
// sentences and returns only a grouping; the caller validates it. No model, no formatter.
export function ollamaFormatter({url = 'http://127.0.0.1:11434', model, timeoutMs = 120_000} = {}) {
  if (!model) return undefined;
  return async (sentences) => {
    const prompt = `Below is a voice note split into numbered sentences. Group the sentences into topic paragraphs, and group paragraphs into sections that each start a new topic. Reply with only JSON: {"sections":[{"title":"short title of at most six words","paragraphs":[[first,last],[first,last]]}]}. Each paragraph is an inclusive range of sentence numbers. Ranges must be in order, contiguous, and together cover every sentence exactly once. A paragraph is a few related sentences; start a new section only when the topic changes. Do not rewrite, summarize, or reorder anything.\n\n${sentences.map((s, i) => `${i + 1}. ${s.replace(/\s+/g, ' ')}`).join('\n')}`;
    const response = await fetch(`${url}/api/generate`, {method: 'POST', signal: AbortSignal.timeout(timeoutMs), headers: {'content-type': 'application/json'},
      body: JSON.stringify({model, stream: false, think: false, format: 'json', prompt,
        options: {num_predict: 4096, temperature: 0, num_ctx: Math.min(32768, Math.max(4096, Math.ceil(prompt.length / 3) + 2048))}})});
    if (!response.ok) throw new Error(`ollama_${response.status}`);
    return JSON.parse((await response.json()).response);
  };
}

// Hands one stored Apple Health document to the health log's importer: plain code, no model, no agent. Resolves with the
// importer's one line of counts; rejects with its last line of standard error, which never carries a value from the document.
// Resolved on each use through the runtime's stable reference when the service has one: a deploy may prune the build this process started in.
export const healthDir = () => process.env.HUMANWARE_RUNTIME_ROOT ? join(process.env.HUMANWARE_RUNTIME_ROOT, 'framework/ops/health/') : fileURLToPath(new URL('../../ops/health/', import.meta.url));
export function healthImporter({python = '/usr/bin/python3', script = `${healthDir()}apple_health.py`, timeZone, dataRoot = process.env.HUMANWARE_DATA_ROOT, timeoutMs = 120_000} = {}) {
  return async (path) => {
    try {
      const {stdout} = await exec(python, [script, ...(timeZone ? ['--tz', timeZone] : []), 'import', path], {timeout: timeoutMs, maxBuffer: 1024 * 1024, env: {...process.env, HUMANWARE_DATA_ROOT: dataRoot}});
      return JSON.parse(stdout.trim().split('\n').pop());
    } catch (error) { throw new Error(String(error.stderr || error.message).trim().split('\n').pop()); }
  };
}

export class VoiceIntake {
  constructor({store, config, evidenceRoot, requestsDir, transcribe, summarize, format, guard, importHealth, slack, gateway, now = () => new Date(), log = (entry) => console.error(JSON.stringify(entry))}) {
    Object.assign(this, {store, config, evidenceRoot, requestsDir, transcribe, summarize, format, guard, importHealth, slack, gateway, now, log});
    this.serial = Promise.resolve();
    this.retitles = new Set();
    this.formats = new Set();
  }

  // Resolves once the serial worker and every in-flight retitle and format have finished.
  async idle() { await this.serial; await Promise.allSettled([...this.retitles, ...this.formats]); }

  audioUrl(id) { return `${this.config.privateOrigin}${this.config.audioPath ?? '/voice-intake/audio/'}${id}`; }
  itemUrl(id) { return `${this.config.privateOrigin}${this.config.itemPath ?? '/voice-intake/item/'}${id}`; }
  videoUrl(id) { return `${this.config.privateOrigin}${this.config.video?.path ?? '/voice-intake/video/'}${id}/`; }
  // The private-domain link to a stored recording, photo or file, or a video session's page; other kinds have none.
  originalUrl(row) { return row.kind === 'audio' ? this.audioUrl(row.id) : row.kind === 'photo' || row.kind === 'file' ? this.itemUrl(row.id) : row.kind === 'video' ? this.videoUrl(row.id) : null; }
  // What a thread's first reply adds after the link: a video session's size, takes and gaps.
  facts(row) { return row.kind === 'video' ? videoFacts(this.store.db, row.id) : []; }

  // Evidence is written before the row exists, create-only. A crash between the two
  // writes leaves identical bytes that the retried upload finds and keeps.
  // The credential that sent it is recorded and decides nothing here but the hourly limit: `tokenId` is the Access service token the
  // edge admitted the request under, if any, and `deviceId` the paired device whose signature the listener verified.
  // `hourlyLimit` bounds the rows one `tokenId` adds in an hour. It is checked with the insert, with no await between, so
  // concurrent sends cannot pass it together; a retry of a stored capture is still a duplicate, and a refusal stores nothing.
  async accept(form, {tokenId = null, deviceId = null, hourlyLimit = Infinity} = {}) {
    const capture = {...await normalizeCapture(form, {maxBytes: this.config.maxBytes ?? 50 * 1024 * 1024, now: this.now(), guard: this.guard}), tokenId, deviceId};
    const result = (status) => ({status, captureId: capture.id, shortcutVersion: capture.shortcutVersion, ...(capture.client ? {client: capture.client} : {})});
    if (this.store.get(capture.id)) return result('duplicate');
    if (this.store.receivedSince(tokenId, new Date(Date.now() - 3600_000).toISOString()) >= hourlyLimit) throw Object.assign(new Error('hourly_capture_limit'), {status: 429});
    const day = capture.capturedAt.slice(0, 10).split('-');
    const directory = join(this.evidenceRoot, day[0], day[1]);
    const path = join(directory, `${capture.id}.${capture.ext}`);
    mkdirSync(directory, {recursive: true, mode: 0o700});
    if (!existsSync(path)) writeFileSync(path, capture.bytes, {mode: 0o600, flag: 'wx'});
    else if (createHash('sha256').update(readFileSync(path)).digest('hex') !== capture.sha256) throw new Error('evidence_conflict');
    const meta = `${path.replace(/\.[^.]+$/, '')}.json`;
    if (!existsSync(meta)) writeFileSync(meta, JSON.stringify({schemaVersion: 1, captureId: capture.id, kind: capture.kind,
      deviceName: capture.deviceName, deviceModel: capture.deviceModel, capturedAt: capture.capturedAt, receivedAt: this.now().toISOString(),
      mediaType: capture.mediaType, bytes: capture.bytes.length, sha256: capture.sha256, shortcutVersion: capture.shortcutVersion, location: location(capture),
      note: capture.note, url: capture.url, fileName: capture.fileName, context: capture.context, client: capture.client, tokenId: capture.tokenId, deviceId: capture.deviceId}, null, 2), {mode: 0o600, flag: 'wx'});
    return result(this.store.insert(capture, path) ? 'accepted' : 'duplicate');
  }

  drain() {
    this.serial = this.serial.then(async () => { for (const row of this.store.open()) await this.advance(row.id); }).catch(() => {});
    return this.serial;
  }

  // Connector submissions must not be posted as the owner, including on retries and edits.
  poster(row) {
    return connector(row) && this.slack.userToken ? this.slack.asBot() : this.slack;
  }

  // A health document posts no root and starts no turn: it is evidence the importer reads. A failure is retried on the
  // next pass, and held with a reason after `maxAttempts`, which the service's health check reports like any held capture.
  async importHealthDocument(row) {
    const started = Date.now();
    try {
      if (!this.importHealth) throw new Error('importer_not_configured');
      const counts = await this.importHealth(row.evidence_path);
      this.store.update(row.id, {state: 'imported'});
      this.log({at: this.now().toISOString(), event: 'health_imported', captureId: row.id, importMs: Date.now() - started, counts});
    } catch (error) {
      const attempts = row.attempts + 1;
      this.log({at: this.now().toISOString(), event: 'health_import_failed', captureId: row.id, attempts, detail: String(error.message).slice(0, 200)});
      this.store.update(row.id, attempts >= (this.config.maxAttempts ?? 5) ? {attempts, state: 'held', reason: 'health_import_failed'} : {attempts});
    }
  }

  async advance(id) {
    let row = this.store.get(id);
    if (row.kind === HEALTH) return this.importHealthDocument(row);
    const hold = (reason) => this.store.update(id, {state: 'held', reason});
    const timing = {};
    const timed = async (name, work) => { const started = Date.now(); try { return await work(); } finally { timing[name] = Date.now() - started; } };
    try {
      if (row.state === 'received') {
        // The root is titled with the transcript's first words so it posts as soon
        // as transcription ends; the summarizer retitles it afterwards.
        // An item's words are its optional note; a photo, file or link may have none.
        const transcript = row.kind === 'audio' ? await timed('transcribeMs', () => this.transcribe(row.evidence_path))
          : WORDS.has(row.kind) ? readFileSync(row.evidence_path, 'utf8') : row.note ?? '';
        if (!transcript && WORDS.has(row.kind)) return hold('empty_transcript');
        this.store.update(id, {state: 'transcribed', transcript, summary: firstTitle({...row, transcript})});
        row = this.store.get(id);
      }
      if (row.state === 'transcribed') {
        // A diagnostic joins its device's thread for the day: no root is posted and the root's title stays the first note's.
        // The worker is serial and roots a row before starting the next, so two first diagnostics cannot both find no root.
        // If an earlier one has none yet because its post failed and will retry, this one waits for it rather than open a second root.
        const peers = row.context === DIAGNOSTIC ? this.store.diagnosticPeers(row, this.config.timeZone) : [];
        const joined = peers.find(peer => peer.root_ts);
        if (!joined && peers.some(peer => peer.earlier && peer.state !== 'held')) return;
        if (joined) {
          this.store.update(id, {state: 'rooted', channel_id: joined.channel_id, root_ts: joined.root_ts});
          row = this.store.get(id);
          this.log({at: this.now().toISOString(), event: 'capture_joined', captureId: id, sinceReceivedMs: Date.now() - Date.parse(row.received_at)});
        } else {
          const root = await timed('rootMs', () => this.poster(row).post({captureId: id, part: 'root', since: row.received_at, text: rootText(row)}));
          this.store.update(id, {state: 'rooted', channel_id: root.channelId, root_ts: root.ts});
          row = this.store.get(id);
          this.log({at: this.now().toISOString(), event: 'capture_rooted', captureId: id, ...timing, sinceReceivedMs: Date.now() - Date.parse(row.received_at)});
          // A video session's title is its label and length; the owner's note is not a title.
          if (row.kind !== 'video' && !trivialTranscript(row.transcript)) this.retitle(row);
        }
      }
      if (row.state === 'rooted') {
        const reply = await this.poster(row).post({captureId: id, part: 'transcript', since: row.received_at, threadTs: row.root_ts, text: transcriptText(row, this.originalUrl(row), undefined, this.facts(row))});
        this.store.update(id, {state: 'posted', transcript_ts: reply.ts});
        row = this.store.get(id);
        this.reformat(row);
      }
      if (row.state === 'dispatching') {
        // RPC idempotency is not guaranteed across gateway restarts. An unknown
        // admission is reconciled from the run, never blindly re-executed.
        const observed = await this.gateway('agent.wait', {runId: row.run_id, timeoutMs: 1}).catch(() => null);
        return observed?.runId === row.run_id && observed.status === 'ok' ? this.store.update(id, {state: 'dispatched'}) : hold('admission_unconfirmed');
      }
      if (row.state === 'posted') {
        // The gateway's `agent` method takes no per-call tool restriction, so an outside app's content would start a turn
        // with the agent's full authority. It starts none, whatever the context: the Slack post is the record.
        if (connector(row)) return this.store.update(id, {state: 'dispatched'});
        // A session with no note has nothing to act on: it is posted and starts no turn.
        if (row.kind === 'video' && !row.note) return this.store.update(id, {state: 'dispatched'});
        const params = this.sessionRequest(row);
        this.store.update(id, {state: 'dispatching', session_key: params.sessionKey, run_id: params.idempotencyKey});
        const result = await this.gateway('agent', params).catch(() => null);
        if (result?.runId !== params.idempotencyKey || !['accepted', 'ok'].includes(result.status)) return hold('admission_unconfirmed');
        this.store.update(id, {state: 'dispatched'});
      }
    } catch {
      // Transcription and reconciled Slack posts are safe to repeat, so they retry before holding.
      const attempts = row.attempts + 1;
      this.store.update(id, attempts >= (this.config.maxAttempts ?? 5) ? {attempts, state: 'held', reason: `${row.state}_failed`} : {attempts});
    }
  }

  // Replaces the root's provisional title with the summarizer's, off the critical
  // path. Any failure leaves the first-words title, which is already correct.
  retitle(row) {
    const started = Date.now();
    const work = (async () => {
      const summary = await this.summarize(row.transcript);
      if (!summary || summary === row.summary) return;
      await this.poster(row).update({channelId: row.channel_id, ts: row.root_ts, text: rootText({...row, summary})});
      this.store.update(row.id, {summary});
      this.log({at: this.now().toISOString(), event: 'capture_retitled', captureId: row.id, summaryMs: Date.now() - started});
    })().catch(error => this.log({at: this.now().toISOString(), event: 'retitle_failed', captureId: row.id, detail: String(error.message).slice(0, 200)}))
      .finally(() => this.retitles.delete(work));
    this.retitles.add(work);
    return work;
  }

  // Edits the raw transcript reply into paragraphs, off the critical path: the model's
  // topic grouping when it validates, else plain paragraphs, so a long note is never
  // left as one block. A repeat after a restart is harmless.
  reformat(row) {
    const sentences = splitSentences(row.transcript);
    if (!this.format || sentences.length < MIN_FORMAT_SENTENCES || wordCount(row.transcript) < MIN_FORMAT_WORDS) return;
    const started = Date.now();
    const work = (async () => {
      let sections, fallback;
      try { sections = validateGrouping(await this.format(sentences), sentences.length); }
      catch (error) { sections = plainParagraphs(sentences); fallback = String(error.message).slice(0, 200); }
      const text = transcriptText(row, this.originalUrl(row), formatTranscript(sentences, sections), this.facts(row));
      if (!text) throw new Error('too_long');
      await this.poster(row).update({channelId: row.channel_id, ts: row.transcript_ts, text});
      this.log({at: this.now().toISOString(), event: 'transcript_formatted', captureId: row.id, formatMs: Date.now() - started, ...(fallback && {fallback})});
    })().catch(error => this.log({at: this.now().toISOString(), event: 'transcript_format_failed', captureId: row.id, detail: String(error.message).slice(0, 200)}))
      .finally(() => this.formats.delete(work));
    this.formats.add(work);
    return work;
  }

  sessionRequest(row) {
    const directory = join(this.requestsDir, row.id);
    mkdirSync(directory, {recursive: true, mode: 0o700});
    const requestPath = join(directory, 'request.json');
    if (!existsSync(requestPath)) writeFileSync(requestPath, JSON.stringify({source: 'voice-intake', captureId: row.id, kind: row.kind,
      device: {name: row.device_name, model: row.device_model}, capturedAt: row.captured_at, location: location({latitude: row.latitude, longitude: row.longitude, locationLabel: row.location_label}),
      audioUrl: row.kind === 'audio' ? this.audioUrl(row.id) : null, itemUrl: row.kind === 'audio' ? null : this.originalUrl(row),
      url: row.url, fileName: row.file_name, mediaType: row.media_type, context: row.context, client: row.client,
      evidencePath: row.evidence_path, transcript: row.transcript, ...(row.kind === 'video' ? {video: videoRecord(this.store.db, row.id)} : {})}, null, 2), {mode: 0o600, flag: 'wx'});
    // A context the instance maps to an agent starts that agent's turn in the same thread; any other goes to the default agent.
    const contexts = this.config.contexts ?? {};
    const agentId = row.context && Object.hasOwn(contexts, row.context) ? contexts[row.context] : this.config.agentId;
    return {
      agentId, sessionKey: `agent:${agentId}:slack:channel:${row.channel_id.toLowerCase()}:thread:${row.root_ts}`,
      channel: 'slack', accountId: agentId, replyChannel: 'slack', replyAccountId: agentId,
      replyTo: `channel:${row.channel_id}`, threadId: row.root_ts, deliver: true,
      idempotencyKey: `voice-intake:${row.id}`, message: livMessage(requestPath, row, {timeZone: this.config.timeZone, dataRoot: process.env.HUMANWARE_DATA_ROOT}),
    };
  }
}

// Posts as the owner when the instance supplies a user token, else as the
// agent's bot. Reads and verification always use the bot token, so the user
// token needs only chat:write. Each post carries metadata naming its capture
// and part, so a lost response is reconciled instead of reposted; when Slack
// refuses metadata for the posting token, posts match on author and text.
// `mrkdwn: false` posts plain text, for callers whose text is not the owner's.
export class SlackPoster {
  constructor({channel, token, userToken, call, eventType = 'voice_intake', mrkdwn}) { Object.assign(this, {channel, token, userToken: userToken || undefined, call, eventType, mrkdwn, metadata: true}); }
  asBot() {
    return Object.assign(Object.create(this), {userToken: undefined, posterUserId: this.botUserId});
  }
  async verify() {
    const auth = await this.call('auth.test', this.token, {});
    const {channel} = await this.call('conversations.info', this.token, {channel: this.channel.channelId});
    if (!auth.user_id || channel?.name !== this.channel.name || channel.is_archived || !channel.is_member) throw new Error('inbox_unavailable');
    const poster = this.userToken ? await this.call('auth.test', this.userToken, {}) : auth;
    if (!poster.user_id) throw new Error('inbox_unavailable');
    this.botUserId = auth.user_id;
    this.posterUserId = poster.user_id;
  }
  async post({captureId, part, since, threadTs, text}) {
    // Without the poster's own id a lost post could not be recognized, so never post.
    if (!this.posterUserId) throw new Error('slack_unverified');
    const marker = `${captureId}:${part}`;
    let cursor;
    do {
      const page = await this.call(threadTs ? 'conversations.replies' : 'conversations.history', this.token, {channel: this.channel.channelId, ts: threadTs,
        oldest: String(Date.parse(since) / 1000 - 60), limit: 200, include_all_metadata: true, cursor});
      const found = page.messages?.find(m => m.user === this.posterUserId && (m.metadata
        ? m.metadata.event_type === this.eventType && m.metadata.event_payload?.marker === marker
        : m.text === text && (threadTs ? m.ts !== threadTs : !m.thread_ts || m.thread_ts === m.ts)));
      if (found) return {channelId: this.channel.channelId, ts: found.ts};
      cursor = page.response_metadata?.next_cursor;
    } while (cursor);
    const body = {channel: this.channel.channelId, thread_ts: threadTs, text, unfurl_links: false, unfurl_media: false, ...(this.mrkdwn === false ? {mrkdwn: false} : {})};
    const metadata = JSON.stringify({event_type: this.eventType, event_payload: {marker}});
    let result;
    try {
      result = await this.call('chat.postMessage', this.userToken ?? this.token, this.metadata ? {...body, metadata} : body);
    } catch (error) {
      if (!this.metadata || !/metadata/i.test(error.message)) throw error;
      this.metadata = false;
      result = await this.call('chat.postMessage', this.userToken ?? this.token, body);
    }
    if (!result.ts || result.channel !== this.channel.channelId) throw new Error('slack_confirmation_missing');
    return {channelId: result.channel, ts: result.ts};
  }
  // One plain bot post outside the intake thread flow (a pairing notice): no
  // metadata, no reconciliation, and no agent is mentioned, so no turn starts.
  async notice(channelId, text) {
    const result = await this.call('chat.postMessage', this.token, {channel: channelId, text, unfurl_links: false, unfurl_media: false});
    if (!result.ts || result.channel !== channelId) throw new Error('slack_confirmation_missing');
    return {channelId, ts: result.ts};
  }
  // Edits a post this poster made, with the token that made it.
  async update({channelId, ts, text}) {
    const result = await this.call('chat.update', this.userToken ?? this.token, {channel: channelId, ts, text});
    if (result.ts !== ts) throw new Error('slack_confirmation_missing');
    return {channelId, ts};
  }
}
