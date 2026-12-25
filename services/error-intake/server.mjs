import http from 'node:http';
import {createHmac, timingSafeEqual} from 'node:crypto';
import {readFileSync} from 'node:fs';
import {join} from 'node:path';
import {AlertPoster, ErrorIntake, POLICIES, Store, normalizeEvent} from './intake.mjs';
import {accessTokenId, gatewayCall} from '../voice-intake/server.mjs';
import {isMainModule} from '../voice-intake/shortcut.mjs';

const HEADERS = {'cache-control': 'no-store', 'referrer-policy': 'no-referrer', 'x-content-type-options': 'nosniff', 'content-type': 'application/json; charset=utf-8'};
export const MAX_BODY_BYTES = 16 * 1024;
export const TOLERANCE_SECONDS = 300;

function send(response, status, value) {
  response.writeHead(status, HEADERS);
  response.end(JSON.stringify(value));
}

// `v1=` + hex HMAC-SHA256(secret, `<timestamp>.<raw body>`), compared in constant time.
export function verifySignature(secret, timestamp, body, signature) {
  if (typeof signature !== 'string' || !/^v1=[0-9a-f]{64}$/.test(signature)) return false;
  const expected = `v1=${createHmac('sha256', secret).update(`${timestamp}.`).update(body).digest('hex')}`;
  return timingSafeEqual(Buffer.from(expected), Buffer.from(signature));
}

export function health(intake, apps) {
  const value = {...intake.store.health(), ready: intake.ready !== false, apps};
  value.ok = value.sqlite && value.ready && value.held === 0 && Object.values(apps).every((state) => state === 'ready');
  return value;
}

// The only target of the edge tunnel's error path. The edge has already required an app's Access service token; its
// client id (the forwarded assertion's `common_name`) names the app, whose secret must have signed this exact body
// within the tolerance. Rejections log a reason code only, never a header or the body.
export function errorHandler(intake, {credentials, apps, maxBytes = MAX_BODY_BYTES, toleranceSeconds = TOLERANCE_SECONDS, now = () => Date.now(),
  log = (entry) => console.error(JSON.stringify(entry))}) {
  return async (request, response) => {
    const reject = (status, reason) => {
      log({at: new Date(now()).toISOString(), event: 'error_event_rejected', status, reason});
      send(response, status, {error: reason});
    };
    try {
      if (request.method === 'GET' && request.url === '/health') { const value = health(intake, apps); return send(response, value.ok ? 200 : 503, value); }
      if (request.method !== 'POST' || request.url !== '/errors') return send(response, 404, {error: 'not_found'});
      if (Number(request.headers['content-length'] ?? 0) > maxBytes) return reject(413, 'oversized');
      const chunks = [];
      let size = 0;
      for await (const chunk of request) {
        size += chunk.length;
        if (size > maxBytes) return reject(413, 'oversized');
        chunks.push(chunk);
      }
      const body = Buffer.concat(chunks);
      const clientId = accessTokenId(request.headers['cf-access-jwt-assertion']);
      const name = clientId && Object.keys(credentials).find((app) => credentials[app].clientId === clientId);
      if (!name) return reject(401, 'unknown_client');
      const timestamp = String(request.headers['x-error-timestamp'] ?? '');
      if (!/^\d{1,12}$/.test(timestamp) || Math.abs(now() / 1000 - Number(timestamp)) > toleranceSeconds) return reject(401, 'stale_timestamp');
      const signature = request.headers['x-error-signature'];
      if (!verifySignature(credentials[name].secret, timestamp, body, signature)) return reject(401, 'bad_signature');
      let parsed;
      try { parsed = JSON.parse(body.toString('utf8')); } catch { return reject(400, 'invalid_json'); }
      const event = normalizeEvent(parsed, {name, ...intake.config.apps[name]});
      const result = intake.accept(event, signature);
      intake.drain();
      return send(response, result.status === 'accepted' ? 202 : 200, {status: result.status});
    } catch (error) {
      return error.status ? reject(error.status, error.message) : reject(503, 'unavailable');
    }
  };
}

// Each app names its agent, a Slack registry entry, a policy per source, and the environment variables its launcher
// fills with its Access client id and secret.
export function validateConfig(config, registry) {
  for (const [name, app] of Object.entries(config.apps ?? {})) {
    const problem = !/^[a-z0-9-]{1,40}$/.test(name) ? 'name' : !/^[a-z0-9-]{1,40}$/.test(app.agentId ?? '') ? 'agentId'
      : !registry?.[app.slackChannel]?.channelId ? 'slackChannel' : !app.env?.clientId || !app.env?.secret ? 'env'
      : !Object.keys(app.sources ?? {}).length || !Object.values(app.sources).every((policy) => POLICIES.has(policy)) ? 'sources' : null;
    if (problem) throw new Error(`error-intake config: app ${name} has an invalid ${problem}`);
  }
  if (!Object.keys(config.apps ?? {}).length) throw new Error('error-intake config: no apps');
  return config;
}

export const slackTokenEnv = (agentId) => `${agentId.toUpperCase().replace(/[^A-Z0-9]/g, '_')}_SLACK_BOT_TOKEN`;

if (isMainModule(import.meta.url, process.argv[1])) {
  process.umask(0o077);
  // <runtime>/framework/services/error-intake/server.mjs -> <runtime>
  const runtime = process.env.HUMANWARE_RUNTIME_ROOT ?? join(import.meta.dirname, '..', '..', '..');
  const data = process.env.HUMANWARE_DATA_ROOT;
  if (!data) throw new Error('HUMANWARE_DATA_ROOT is required');
  const registry = JSON.parse(readFileSync(join(runtime, 'config/channels/slack.json'))).registry;
  const config = validateConfig(JSON.parse(readFileSync(process.env.ERROR_INTAKE_CONFIG ?? join(runtime, 'config/services/error-intake/config.json'))), registry);
  const {slackApi: call} = await import('../../ops/openclaw/plugins/run-signature/plugin-runtime.mjs');
  const stateDir = config.dataDir ?? join(data, 'working/projects/error-intake');
  const store = new Store(join(stateDir, 'errors.sqlite3'));
  const credentials = {}, slack = {}, apps = {};
  for (const [name, app] of Object.entries(config.apps)) {
    const clientId = process.env[app.env.clientId], secret = process.env[app.env.secret], token = process.env[slackTokenEnv(app.agentId)];
    apps[name] = clientId && secret && token ? 'unverified' : 'unconfigured';
    if (apps[name] === 'unconfigured') continue;
    credentials[name] = {clientId, secret};
    slack[name] = new AlertPoster({channel: registry[app.slackChannel], token, call});
  }
  const intake = new ErrorIntake({store, config: {...config, dataDir: stateDir}, slack, gateway: gatewayCall, requestsDir: join(stateDir, 'requests')});
  const tick = async () => {
    for (const name of Object.keys(slack)) apps[name] = await slack[name].verify().then(() => 'ready', () => 'unverified');
    intake.ready = Object.values(apps).every((state) => state === 'ready');
    if (intake.ready) await intake.drain();
  };
  const server = http.createServer({headersTimeout: 10000, requestTimeout: 15000}, errorHandler(intake, {credentials, apps, maxBytes: config.maxBodyBytes, toleranceSeconds: config.toleranceSeconds}));
  server.listen(Number(config.port ?? 8802), '127.0.0.1', () => {
    tick();
    const timer = setInterval(tick, 30000);
    for (const signal of ['SIGTERM', 'SIGINT']) process.on(signal, () => {
      clearInterval(timer);
      server.close(() => intake.serial.finally(() => { store.close(); process.exit(0); }));
    });
  });
}
