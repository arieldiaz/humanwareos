import http from 'node:http';
import {execFile} from 'node:child_process';
import {createHash, randomUUID} from 'node:crypto';
import {createReadStream, readFileSync} from 'node:fs';
import {mkdir, open, readFile, readdir, rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {promisify} from 'node:util';
import {DEVICE_CAPTURE_PATH, Devices, deviceCaptureUrl, deviceVideoUrl, pairingNotice} from './devices.mjs';
import {SlackPoster, Store, VoiceIntake, audioGuard, healthImporter, ollamaFormatter, ollamaSummarizer, sentMessage} from './intake.mjs';
import {isMainModule} from './shortcut.mjs';
import {whisperCppTranscriber} from './transcriber.mjs';
import {VIDEO_ROUTE, VideoSessions, clearVideoSpool, videoHandler} from './video.mjs';

const exec = promisify(execFile);
const HEADERS = {'cache-control': 'no-store', 'referrer-policy': 'no-referrer', 'x-content-type-options': 'nosniff'};
// What the device shows for each outcome; reason codes stay in the service log.
const MESSAGES = {
  empty_audio: 'Recording was empty', empty_text: 'Recording was empty', audio_or_text_required: 'Recording was empty',
  audio_not_file: 'Not sent: recording was not attached', oversized: 'Not sent: too large',
  unsupported_audio: 'Not sent: recording format not supported', text_too_long: 'Not sent: dictation too long',
  empty_file: 'Not sent: file was empty', file_not_file: 'Not sent: file was not attached', unsupported_file: 'Not sent: only photos and PDFs are accepted',
  invalid_url: 'Not sent: link unreadable', invalid_note: 'Not sent: note unreadable', note_too_long: 'Not sent: note too long',
  silent_audio: 'Recording was silent: check the Mac\'s input device in System Settings → Sound', too_short: 'Recording was too short',
  form_required: 'Not sent: upload unreadable', invalid_form: 'Not sent: upload unreadable', unavailable: 'Mini unavailable: try again soon', idle_timeout: 'Not sent: upload stalled', aborted: 'Not sent: upload interrupted',
  malformed_signature: 'Not sent: this device is not paired', unknown_device: 'Not sent: this device is not paired', revoked_device: 'Not sent: this device is not paired',
  bad_signature: 'Not sent: this device is not paired', body_mismatch: 'Not sent: upload damaged', busy: 'Busy: it will retry',
};

// A failure after a response has started can only end that response; writing a
// second status would throw and take the whole service down.
function send(response, status, value) {
  if (response.headersSent) return response.destroy();
  response.writeHead(status, {...HEADERS, 'content-type': 'application/json; charset=utf-8'});
  response.end(JSON.stringify(value));
}

function health(intake, response) {
  const value = {...intake.store.health(), ready: intake.ready !== false};
  value.ok = value.sqlite && value.ready && value.held === 0;
  return send(response, value.ok ? 200 : 503, value);
}

// The Access service token an admitted request used. The edge validates the
// signed token before forwarding (the tunnel requires it for this hostname), so
// this only reads its `common_name`, which for a service token is its client ID.
// A missing, unreadable or odd value is null and never refuses a capture: a
// Shortcut or app may arrive by a route with no token.
export function accessTokenId(header) {
  try {
    const claims = JSON.parse(Buffer.from(String(header).split('.')[1], 'base64url').toString('utf8'));
    return typeof claims.common_name === 'string' && /^[A-Za-z0-9._-]{1,200}$/.test(claims.common_name) ? claims.common_name : null;
  } catch { return null; }
}

// A caller-controlled header as it appears in a log line: short, with no control characters or line breaks.
const loggable = (value, max = 100) => (value == null ? null : String(value).slice(0, max).replace(/[\u0000-\u001f\u007f-\u009f\u2028\u2029]/g, ''));
// Rejections of a request that never named a known device are logged at most this many a minute; the rest are counted.
const REJECT_LOG_LIMIT = 10;
const REJECT_LOG_WINDOW_MS = 60000;

const reject = (status, reason) => Object.assign(new Error(reason), {status});
const params = (value) => Object.fromEntries([...value.matchAll(/;\s*([^=;\s]+)\s*=\s*(?:"((?:[^"\\]|\\.)*)"|([^;]*))/g)]
  .map(([, key, quoted, bare]) => [key.toLowerCase(), quoted != null ? quoted.replace(/\\(.)/g, '$1') : bare.trim()]));
const extended = (value) => { try { return decodeURIComponent(value.replace(/^[^']*'[^']*'/, '')); } catch { return value; } };

// Parses a capture form without trusting any one client's framing: any boundary
// (declared or, failing that, read from the first line), CRLF or bare LF line
// ends, a missing closing delimiter, and plain or RFC 5987 file names. A
// urlencoded form is accepted too, so a text-only upload is never refused.
export function parseForm(body, type = '') {
  const media = type.split(';')[0].trim().toLowerCase();
  const form = new FormData();
  if (media === 'application/x-www-form-urlencoded') {
    for (const [key, value] of new URLSearchParams(body.toString('utf8'))) form.append(key, value);
    return form;
  }
  const sniffed = /^(?:\r?\n)*--([^\r\n]{1,200}?)[ \t]*\r?\n/.exec(body.subarray(0, 256).toString('latin1'))?.[1];
  if (media !== 'multipart/form-data' && !sniffed) throw reject(415, 'form_required');
  const boundary = params(type).boundary || sniffed;
  const delimiter = boundary && Buffer.from(`--${boundary}`);
  let at = delimiter ? body.indexOf(delimiter) : -1;
  if (at < 0) throw reject(400, 'invalid_form');
  while (body.subarray(at + delimiter.length, at + delimiter.length + 2).toString('latin1') !== '--') {
    const start = body.indexOf('\n', at + delimiter.length) + 1;
    if (!start) break;
    const next = body.indexOf(delimiter, start);
    let part = body.subarray(start, next < 0 ? body.length : next);
    if (part.at(-1) === 0x0a) part = part.subarray(0, part.at(-2) === 0x0d ? -2 : -1);
    const split = /\r?\n\r?\n/.exec(part.subarray(0, 16 * 1024).toString('latin1'));
    if (!split) throw reject(400, 'invalid_form');
    const headers = Object.fromEntries(part.subarray(0, split.index).toString('utf8').split(/\r?\n/)
      .map(line => /^([^:]+):\s*(.*)$/.exec(line)).filter(Boolean).map(([, key, value]) => [key.trim().toLowerCase(), value]));
    const disposition = params(headers['content-disposition'] ?? '');
    const content = part.subarray(split.index + split[0].length);
    const filename = disposition['filename*'] != null ? extended(disposition['filename*']) : disposition.filename;
    if (disposition.name != null) {
      if (filename != null) form.append(disposition.name, new File([content], filename || 'upload', {type: headers['content-type'] ?? ''}));
      else form.append(disposition.name, content.toString('utf8'));
    }
    if (next < 0) break;
    at = next;
  }
  return form;
}

// Uploads are spooled to <spoolDir>/upload-<id>.part, so memory never holds the body twice.
const SPOOL = /^upload-[0-9a-f-]{36}\.part$/;
const MAX_UPLOAD_MS = 30 * 60 * 1000;

// Removes spool files a crash left behind. Call once at startup, before listening.
export async function clearSpool(dir) {
  await mkdir(dir, {recursive: true, mode: 0o700});
  await Promise.all((await readdir(dir)).filter(name => SPOOL.test(name)).map(name => rm(join(dir, name), {force: true})));
}

// Capture requests. The capture listener, the only target of the edge tunnel,
// answers `/capture`, reached only through the edge, which enforces the
// Cloudflare Access service token before a request reaches loopback. Given
// `devices`, the handler also answers `/device/capture`; only the originals
// listener passes it, so that path exists only behind the private domain. It
// requires a paired device's signature over `signedPath`, checked
// from the headers before any of the body is read (see devices.mjs); it never
// reads the Access header. Every rejection is logged with its reason, request
// framing (bounded, printable), elapsed time, and bytes received, never the
// body, the signature, or the Access headers. A device-path request that named
// no known device is logged at most REJECT_LOG_LIMIT times a minute, then one
// summary line counts the rest, so a caller with no credential cannot grow the log. A body may take as long as it likes while bytes keep
// arriving; it is cut only after idleMs without any.
export function captureHandler(intake, {maxBytes = 95 * 1024 * 1024, idleMs = 60000, spoolDir = join(tmpdir(), 'voice-intake-spool'),
  devices, signedPath, maxDeviceUploads = 4, log = (entry) => console.error(JSON.stringify(entry))} = {}) {
  // Multipart framing adds a little to the payload limit.
  const limit = maxBytes + 64 * 1024;
  // Signed bodies being received now: at most maxDeviceUploads, and one per body digest per device,
  // so a recorded request replayed slowly holds one slot, not all of them.
  const receiving = new Set();
  let deviceUploads = 0;
  let windowStart = 0, logged = 0, suppressed = 0;
  const throttled = () => {
    const now = Date.now();
    if (now - windowStart >= REJECT_LOG_WINDOW_MS) {
      if (suppressed) log({at: new Date(now).toISOString(), event: 'capture_rejected_suppressed', suppressed, windowMs: REJECT_LOG_WINDOW_MS});
      windowStart = now; logged = 0; suppressed = 0;
    }
    if (logged < REJECT_LOG_LIMIT) { logged += 1; return false; }
    suppressed += 1;
    return true;
  };
  return async (request, response) => {
    const requestId = randomUUID();
    const started = Date.now();
    let received = 0;
    const path = join(spoolDir, `upload-${requestId}.part`);
    let file, idle = false, timer, deviceId = null, slot = null;
    const cleanup = async () => { clearTimeout(timer); await file?.close().catch(() => {}); file = undefined; await rm(path, {force: true}).catch(() => {}); };
    // The spool file is gone before the device hears the rejection.
    const fail = async (status, reason, detail) => {
      await cleanup();
      if (deviceId || request.url !== DEVICE_CAPTURE_PATH || !throttled()) {
        log({at: new Date().toISOString(), event: 'capture_rejected', requestId, status, reason, contentType: loggable(request.headers['content-type']),
          contentLength: loggable(request.headers['content-length'], 20), elapsedMs: Date.now() - started, receivedBytes: received,
          ...(deviceId ? {deviceId} : {}), ...(detail ? {detail} : {})});
      }
      send(response, status, {error: reason, requestId, message: MESSAGES[reason] ?? 'Not sent: bad request'});
    };
    // A refusal before the body: answer and close the connection without reading it.
    const closing = () => {
      response.setHeader('connection', 'close');
      response.once('finish', () => request.destroy());
    };
    const refuse = async (status, reason) => {
      closing();
      return fail(status, reason);
    };
    try {
      if (request.method === 'GET' && request.url === '/health') return health(intake, response);
      const paired = request.url === DEVICE_CAPTURE_PATH;
      if (request.method !== 'POST' || !(request.url === '/capture' || (paired && devices))) {
        // Nothing here wants a body, so a stalled one must not hold the connection.
        closing();
        return send(response, 404, {error: 'not_found'});
      }
      let auth;
      if (paired) {
        auth = devices.authenticate(request, {maxBytes: limit, path: signedPath});
        deviceId = auth.device?.id ?? auth.deviceId ?? null;
        if (auth.reason) return await refuse(auth.status, auth.reason);
        const key = `${deviceId}:${auth.digest}`;
        if (deviceUploads >= maxDeviceUploads || receiving.has(key)) return await refuse(429, 'busy');
        deviceUploads += 1; receiving.add(slot = key);
      }
      const hash = paired ? createHash('sha256') : null;
      await mkdir(spoolDir, {recursive: true, mode: 0o700});
      file = await open(path, 'wx', 0o600);
      const arm = () => { timer = setTimeout(() => { idle = true; request.destroy(); }, idleMs); };
      arm();
      for await (const chunk of request) {
        clearTimeout(timer);
        received += chunk.length;
        if (received > limit) return await (paired ? refuse(413, 'oversized') : fail(413, 'oversized'));
        hash?.update(chunk);
        await file.write(chunk);
        arm();
      }
      clearTimeout(timer);
      await file.close(); file = undefined;
      if (paired) {
        // The signature named this body's digest; any other body was not what the device signed.
        if (hash.digest('hex') !== auth.digest) return await fail(400, 'body_mismatch');
        // A revocation that landed while the body was arriving applies to this request too.
        if (devices.get(deviceId)?.revoked_at) return await fail(401, 'revoked_device');
      }
      const body = await readFile(path);
      await rm(path, {force: true});
      const form = parseForm(body, request.headers['content-type']);
      // A paired capture is named as the device was paired, whatever the form claims; the id digests that name too.
      if (paired) { form.set('deviceName', auth.device.name); form.set('deviceModel', auth.device.model); }
      const result = await intake.accept(form, paired ? {deviceId} : {tokenId: accessTokenId(request.headers['cf-access-jwt-assertion'])});
      if (paired && result.status === 'accepted') devices.touch(deviceId);
      intake.drain();
      return send(response, result.status === 'accepted' ? 202 : 200, {...result, requestId, message: sentMessage(result)});
    } catch (error) {
      if (idle) return await fail(408, 'idle_timeout');
      if (request.aborted || error.code === 'ECONNRESET') return await fail(499, 'aborted');
      return error.status ? await fail(error.status, error.message) : await fail(503, 'unavailable', error.message);
    } finally {
      if (slot) { deviceUploads -= 1; receiving.delete(slot); }
      await cleanup();
    }
  };
}

// Originals listener: reached only through the private domain's existing access
// boundary. It serves a stored recording at /audio/<id> and a stored photo or
// file at /item/<id>, with byte ranges for media players. Only types the
// capture listener recognized from their bytes are ever stored, and each is
// served under that type with sniffing disabled. A paired device's captures
// arrive here too (`deviceCapture`), and so do its video sessions and their
// read-back (`video`, see video.mjs), never on the tunnel's listener.
// Node's whole-request limit belongs to a listener, and a movie needs none. So the
// private listener is created without one, and every request there that is not a
// video route gets the limit here (`requestLimitMs`), as it had before video.
function limitWholeRequest(request, response, ms) {
  const timer = setTimeout(() => {
    if (request.complete) return;
    if (response.headersSent) return request.destroy();
    response.writeHead(408, {connection: 'close'}).end(() => request.destroy());
  }, ms);
  response.once('close', () => clearTimeout(timer));
}

export function audioHandler(intake, {devices, privateOrigin, captureUrl, deviceCapture, video, requestLimitMs, notify, log = (entry) => console.error(JSON.stringify(entry))} = {}) {
  const manage = devices && devicesHandler(devices, {privateOrigin, captureUrl, notify, log});
  return async (request, response) => {
    if (requestLimitMs && !(video && VIDEO_ROUTE.test(request.url ?? ''))) limitWholeRequest(request, response, requestLimitMs);
    if (request.method === 'GET' && request.url === '/health') return health(intake, response);
    if (deviceCapture && request.url === DEVICE_CAPTURE_PATH) return deviceCapture(request, response);
    if (video && VIDEO_ROUTE.test(request.url ?? '')) return video(request, response);
    if (manage && /^\/devices(\/|$)/.test(request.url ?? '')) return manage(request, response);
    const [, route, id] = (request.method === 'GET' && /^\/(audio|item)\/([0-9a-f]{32})$/.exec(request.url ?? '')) || [];
    const row = id && intake.store.get(id);
    if (!row || !(route === 'audio' ? row.kind === 'audio' : row.kind === 'photo' || row.kind === 'file')) return send(response, 404, {error: 'not_found'});
    const range = /^bytes=(\d*)-(\d*)$/.exec(request.headers.range ?? '');
    let start = 0, end = row.bytes - 1;
    if (range) {
      start = range[1] ? Number(range[1]) : Math.max(0, row.bytes - Number(range[2]));
      end = range[1] && range[2] ? Math.min(Number(range[2]), end) : end;
      if (start > end || start >= row.bytes) { response.writeHead(416, {...HEADERS, 'content-range': `bytes */${row.bytes}`}); return response.end(); }
    }
    response.writeHead(range ? 206 : 200, {...HEADERS, 'content-type': row.media_type, 'accept-ranges': 'bytes', 'content-length': end - start + 1,
      'content-disposition': `inline; filename="${id}.${row.evidence_path.split('.').pop()}"`, ...(range ? {'content-range': `bytes ${start}-${end}/${row.bytes}`} : {})});
    createReadStream(row.evidence_path, {start, end}).on('error', () => response.destroy()).pipe(response);
  };
}

// The Devices page and its endpoints, served only by the originals listener and
// so only behind the private domain's boundary. Whoever reaches that boundary
// can pair and revoke, so every pairing is announced to the owner (`notify`)
// before the device can be used, and one that cannot be announced is undone. The page's own requests must come from the private
// origin (Origin header and JSON body, which a page elsewhere cannot send
// without a preflight this listener never answers). Pairing itself comes from
// the app, which holds the one-time ticket and proves it holds the key.
// The page's files are read once, when the handler is made: a later request never
// reads the build's directory, which a deploy may have removed from under a running service.
const PAGE = join(import.meta.dirname, 'devices');
const ASSETS = {'/devices/': ['index.html', 'text/html; charset=utf-8'], '/devices/devices.js': ['devices.js', 'text/javascript; charset=utf-8'],
  '/devices/view.js': ['view.js', 'text/javascript; charset=utf-8'], '/devices/qr.js': ['qr.js', 'text/javascript; charset=utf-8'], '/devices/devices.css': ['devices.css', 'text/css; charset=utf-8']};
const loadPage = (directory) => Object.fromEntries(Object.entries(ASSETS).map(([url, [file, type]]) => [url, {type, body: readFileSync(join(directory, file))}]));
const PAGE_POLICY = "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self'; form-action 'none'; base-uri 'none'; frame-ancestors 'none'";

export function devicesHandler(devices, {privateOrigin, captureUrl, notify, page = PAGE, log = (entry) => console.error(JSON.stringify(entry))} = {}) {
  const origin = privateOrigin ? new URL(privateOrigin).origin : null;
  const assets = loadPage(page);
  const json = async (request) => {
    if (!/^application\/json\s*(;|$)/i.test(request.headers['content-type'] ?? '')) throw reject(415, 'json_required');
    let size = 0; const chunks = [];
    for await (const chunk of request) { size += chunk.length; if (size > 16 * 1024) throw reject(413, 'oversized'); chunks.push(chunk); }
    try { return JSON.parse(Buffer.concat(chunks).toString('utf8')); } catch { throw reject(400, 'invalid_json'); }
  };
  // The page's own requests: from the private origin's own pages, never another site.
  const sameOrigin = (request) => Boolean(origin) && request.headers.origin === origin
    && (request.headers['sec-fetch-site'] == null || request.headers['sec-fetch-site'] === 'same-origin');
  return async (request, response) => {
    const {method, url} = request;
    try {
      if (method === 'GET' && url === '/devices') { response.writeHead(308, {...HEADERS, location: 'devices/'}); return response.end(); }
      if (method === 'GET' && assets[url]) {
        response.writeHead(200, {...HEADERS, 'content-type': assets[url].type, 'content-security-policy': PAGE_POLICY, 'x-frame-options': 'DENY'});
        return response.end(assets[url].body);
      }
      if (method === 'GET' && url === '/devices/list') return send(response, 200, {devices: devices.list(), pairing: Boolean(notify)});
      if (method !== 'POST') return send(response, 404, {error: 'not_found'});
      if (url === '/devices/ticket' || url === '/devices/revoke') {
        if (!sameOrigin(request)) return send(response, 403, {error: 'cross_origin'});
        const body = await json(request);
        if (url === '/devices/revoke') {
          if (!devices.revoke(body?.id)) return send(response, 404, {error: 'not_found'});
          log({at: new Date().toISOString(), event: 'device_revoked', deviceId: body.id});
          return send(response, 200, {revoked: body.id});
        }
        if (!notify) return send(response, 503, {error: 'pairing_not_configured'});
        const ticket = devices.mint();
        return ticket ? send(response, 201, {...ticket, captureUrl}) : send(response, 429, {error: 'too_many_tickets'});
      }
      if (url === '/devices/pair') {
        // The app posts this; a browser page never does.
        if (request.headers.origin != null) return send(response, 403, {error: 'cross_origin'});
        if (!notify) return send(response, 503, {error: 'pairing_not_configured'});
        const result = devices.pair(await json(request) ?? {});
        if (result.error) {
          log({at: new Date().toISOString(), event: 'pairing_refused', reason: result.error});
          return send(response, result.error === 'invalid_ticket' ? 403 : 400, {error: result.error});
        }
        // The device id is returned only after the owner has been told, and the device is unusable until then.
        try {
          await notify(result);
        } catch (error) {
          devices.forget(result.deviceId);
          log({at: new Date().toISOString(), event: 'pairing_unconfirmed', deviceId: result.deviceId, detail: String(error.message).slice(0, 200)});
          return send(response, 503, {error: 'pairing_unconfirmed'});
        }
        devices.confirm(result.deviceId);
        log({at: new Date().toISOString(), event: 'device_paired', deviceId: result.deviceId});
        return send(response, 201, {deviceId: result.deviceId, captureUrl});
      }
      return send(response, 404, {error: 'not_found'});
    } catch (error) {
      return send(response, error.status ?? 503, {error: error.status ? error.message : 'unavailable'});
    }
  };
}

export async function gatewayCall(method, params) {
  // The CLI resolves gateway credentials from protected configuration. The message
  // carries only the request-record path, so no transcript is placed in argv.
  const {stdout} = await exec(process.env.OPENCLAW_BIN ?? 'openclaw', ['gateway', 'call', method, '--params', JSON.stringify(params), '--json', '--timeout', '15000'], {timeout: 20000, maxBuffer: 1024 * 1024});
  return JSON.parse(stdout);
}

if (isMainModule(import.meta.url, process.argv[1])) {
  process.umask(0o077);
  // <runtime>/framework/services/voice-intake/server.mjs -> <runtime>
  const runtime = process.env.HUMANWARE_RUNTIME_ROOT ?? join(import.meta.dirname, '..', '..', '..');
  const data = process.env.HUMANWARE_DATA_ROOT;
  if (!data) throw new Error('HUMANWARE_DATA_ROOT is required');
  const config = JSON.parse(readFileSync(process.env.VOICE_INTAKE_CONFIG ?? join(runtime, 'config/services/voice-intake/config.json')));
  if (!config.agentId || !config.privateOrigin) throw new Error('voice-intake config requires agentId and privateOrigin');
  const token = process.env.VOICE_INTAKE_SLACK_BOT_TOKEN;
  if (!token) throw new Error('voice_intake_slack_token_missing');
  // Optional owner token: root and transcript appear as the owner, never mentioning the agent.
  const userToken = process.env.VOICE_INTAKE_SLACK_USER_TOKEN;
  const registry = JSON.parse(readFileSync(join(runtime, 'config/channels/slack.json'))).registry;
  const channel = registry[config.slackChannel ?? 'inbox'];
  const {slackApi} = await import('../../ops/openclaw/plugins/run-signature/plugin-runtime.mjs');
  const stateDir = config.dataDir ?? join(data, 'working/projects/voice-intake');
  const store = new Store(join(stateDir, 'captures.sqlite3'));
  const slack = new SlackPoster({channel, token, userToken, call: slackApi});
  const intake = new VoiceIntake({store, config, slack, gateway: gatewayCall, requestsDir: join(stateDir, 'requests'),
    evidenceRoot: config.evidenceRoot ?? join(data, 'evidence/voice/captures'),
    transcribe: whisperCppTranscriber(config.transcriber), summarize: ollamaSummarizer(config.summary), format: ollamaFormatter(config.summary), guard: audioGuard(config.audioGuard),
    importHealth: healthImporter({timeZone: config.timeZone, dataRoot: data})});
  // A time lapse needs no Slack, so the video pass starts first.
  const tick = async () => { video.drain(); try { await slack.verify(); intake.ready = true; await intake.drain(); } catch { intake.ready = false; } };
  const spoolDir = config.spoolDir ?? join(stateDir, 'spool');
  await clearSpool(spoolDir);
  // The handler enforces the idle limit; requestTimeout is only a backstop on total upload time.
  const devices = new Devices(store.db);
  // Pairing notices go to the registry's `noticeChannel` (default `ops`), else the intake channel.
  const noticeChannel = registry[config.noticeChannel ?? 'ops'] ?? channel;
  const devicesUrl = new URL(config.devicesPath ?? '/voice-intake/devices/', config.privateOrigin).href;
  const notify = (paired) => slack.notice(noticeChannel.channelId, pairingNotice(paired, {devicesUrl, timeZone: config.timeZone}));
  const uploads = {maxBytes: config.maxBytes, idleMs: config.idleTimeoutMs, spoolDir};
  const timeouts = {headersTimeout: 30000, requestTimeout: MAX_UPLOAD_MS};
  const captureUrl = deviceCaptureUrl(devicesUrl);
  // A movie may take hours to arrive over Wi-Fi, so the private listener itself has no whole-request limit; its handler applies the limit to everything but video.
  const privateTimeouts = {headersTimeout: 30000, requestTimeout: 0};
  const videoSpool = join(spoolDir, 'video');
  await clearVideoSpool(videoSpool);
  const video = new VideoSessions({db: store.db, intake, devices, config: config.video, evidenceRoot: config.video?.evidenceRoot ?? join(data, 'evidence/video/sessions'),
    derivedRoot: config.video?.derivedRoot ?? join(data, 'generated/video'), spoolDir: videoSpool, timeZone: config.timeZone, maxAttempts: config.maxAttempts,
    ffmpeg: config.transcriber?.ffmpeg, notify: (text) => slack.notice(noticeChannel.channelId, text)});
  const capture = http.createServer(timeouts, captureHandler(intake, uploads));
  const audio = http.createServer(privateTimeouts, audioHandler(intake, {devices, privateOrigin: config.privateOrigin, captureUrl: captureUrl.href, notify, requestLimitMs: MAX_UPLOAD_MS,
    deviceCapture: captureHandler(intake, {...uploads, devices, signedPath: captureUrl.pathname}),
    video: videoHandler(video, {devices, signedBase: deviceVideoUrl(devicesUrl).pathname, idleMs: config.idleTimeoutMs})}));
  capture.listen(Number(config.capturePort ?? 8800), '127.0.0.1');
  audio.listen(Number(config.audioPort ?? 8801), '127.0.0.1', () => {
    tick();
    const timer = setInterval(tick, 30000);
    for (const signal of ['SIGTERM', 'SIGINT']) process.on(signal, () => {
      clearInterval(timer);
      capture.close(); audio.close(() => Promise.all([intake.idle(), video.idle()]).finally(() => { store.close(); process.exit(0); }));
    });
  });
}
