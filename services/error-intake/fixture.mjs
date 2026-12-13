import {mkdtempSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {ErrorIntake, Store} from './intake.mjs';

// Synthetic fixtures; no Slack, gateway, or network. The sender is Studiolinos `src/server/error-intake.ts`.
export const SECRET = 'intake-signing-secret';
export const CLIENT_ID = 'client.access';
export const T0 = Date.parse('2026-12-13T10:00:00Z');
export const APP = {
  agentId: 'liv', slackChannel: 'ops', repo: 'arieldiaz/studiolinos',
  guides: ['docs/engineering/release.md#production-alerting', '.github/workflows/production-diagnostics.yml'],
  env: {clientId: 'ERROR_INTAKE_STUDIOLINOS_CLIENT_ID', secret: 'ERROR_INTAKE_STUDIOLINOS_CLIENT_SECRET'},
  sources: {pages: 'investigate', 'media-worker': 'investigate', 'mailer-worker': 'investigate', browser: 'alert'},
};
export const CONFIG = {rootsPerHour: 5, quietDays: 7, apps: {studiolinos: APP}};

const hex = (buffer) => [...new Uint8Array(buffer)].map((byte) => byte.toString(16).padStart(2, '0')).join('');

// The sender's signErrorEvent, unchanged.
export async function signErrorEvent(secret, timestamp, body) {
  const key = await crypto.subtle.importKey('raw', new TextEncoder().encode(secret), {name: 'HMAC', hash: 'SHA-256'}, false, ['sign']);
  return `v1=${hex(await crypto.subtle.sign('HMAC', key, new TextEncoder().encode(`${timestamp}.${body}`)))}`;
}

// The sender's fingerprint, unchanged.
async function fingerprint(event) {
  const shape = event.message.toLowerCase().replace(/\[[a-z]+\]/g, '').replace(/[0-9a-f]{8,}|\d+/g, '0').slice(0, 80);
  const key = [event.source === 'browser' ? 'browser' : 'server', event.kind, event.errorClass, event.route, event.workload, event.code, event.status, shape].join('|');
  return hex(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(key))).slice(0, 16);
}

// An event as buildErrorEvent emits it: the same keys in the same order.
export async function senderEvent({source = 'pages', kind = 'exception', errorClass = 'Error', message = '', route = null, workload = null, code = null, status = null},
  {runIds = [], count = 1, release = null} = {}, occurredAt = new Date(T0).toISOString()) {
  const base = {schema: 'studiolinos.error/1', app: 'studiolinos', source, kind, errorClass, message, route, workload, code, status};
  return {...base, fingerprint: await fingerprint(base), runIds, count, release, occurredAt};
}

// Payloads copied from the sender's own tests (src/server/error-intake.test.ts, src/lib/error-capture.test.ts).
const abandoned = Array.from({length: 8}, (_, index) => `00000000-0000-4000-8000-00000000000${index}`);
export const SENDER_PAYLOADS = {
  pages: [{source: 'pages', kind: 'exception', errorClass: 'TypeError', message: 'verify failed for [redacted] token=[redacted] [value] from [ip]', route: '/api/ai/comments'}, {release: '4e412f4abc'}],
  browser: [{source: 'browser', kind: 'exception', errorClass: 'TypeError', message: 'x.map is not a function', route: 'project', code: 'error'}, {release: '4e412f4'}],
  abandoned: [{source: 'media-worker', kind: 'run_abandoned', errorClass: 'abandoned', message: 'No result within 15 minutes', workload: 'game_edit', code: 'timeout'}, {runIds: abandoned, count: 8}],
  media: [{source: 'media-worker', kind: 'run_failed', errorClass: 'Error', message: 'provider 503', workload: 'media_video', code: 'queue.retries_exhausted'}, {runIds: ['33333333-3333-4333-8333-333333333333']}],
};

// What cloudflared forwards after Access admitted a service token: an assertion whose `common_name` is the client id.
export const assertion = (commonName = CLIENT_ID) => `e30.${Buffer.from(JSON.stringify({common_name: commonName})).toString('base64url')}.c2ln`;

export async function signedRequest(event, {secret = SECRET, timestamp = String(Math.floor(T0 / 1000)), clientId = CLIENT_ID, body = JSON.stringify(event)} = {}) {
  return {body, headers: {'content-type': 'application/json', 'cf-access-client-id': clientId, 'cf-access-client-secret': secret,
    'cf-access-jwt-assertion': assertion(clientId), 'x-error-timestamp': timestamp, 'x-error-signature': await signErrorEvent(secret, timestamp, body)}};
}

export function fixture({gateway, slack: overrides = {}, config = CONFIG} = {}) {
  const root = mkdtempSync(join(tmpdir(), 'error-intake-'));
  const clock = {now: T0};
  const posts = [], calls = [], logs = [], permalinks = [];
  const slack = {studiolinos: {
    post: async (args) => { posts.push(args); return {channelId: 'C0OPS', ts: `1797.${String(posts.length).padStart(6, '0')}`}; },
    permalink: async (channel, ts) => { permalinks.push([channel, ts]); return `https://example.slack.com/archives/${channel}/p${ts.replace('.', '')}`; },
    ...overrides,
  }};
  const intake = new ErrorIntake({
    store: new Store(join(root, 'errors.sqlite3')), config: {...config, dataDir: root}, slack, requestsDir: join(root, 'requests'),
    gateway: gateway ?? (async (method, params) => { calls.push([method, params]); return {runId: params.idempotencyKey, status: 'accepted'}; }),
    now: () => new Date(clock.now), log: (entry) => logs.push(entry),
  });
  return {root, intake, posts, calls, logs, permalinks, clock};
}
