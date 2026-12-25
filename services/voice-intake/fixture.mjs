import {mkdtempSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {Store, VoiceIntake} from './intake.mjs';
import {SHORTCUT_VERSION} from './shortcut.mjs';

// Synthetic capture fixtures; no Slack, gateway, Whisper, or network.
export const M4A = Buffer.concat([Buffer.from([0, 0, 0, 24]), Buffer.from('ftypM4A '), Buffer.alloc(64, 1)]);
export const NOW = new Date('2026-11-06T16:05:00Z');

export const JPEG = Buffer.concat([Buffer.from([0xff, 0xd8, 0xff, 0xe0]), Buffer.from('\0\x10JFIF'), Buffer.alloc(48, 2)]);
export const PDF = Buffer.from('%PDF-1.7\n1 0 obj\n<<>>\nendobj\n%%EOF\n');

export function captureForm({audio = M4A, text, deviceName = 'Ariel’s iPhone', deviceModel = 'iPhone', capturedAt = '2026-11-06T11:03:12-05:00', location, shortcutVersion = String(SHORTCUT_VERSION),
  file, fileName = 'IMG_0001.jpg', url, note, client, context} = {}) {
  const form = new FormData();
  if (audio) form.append('audio', new Blob([audio]), 'Recording.m4a');
  if (text != null) form.append('text', text);
  if (file) form.append('file', new Blob([file]), fileName);
  for (const [key, value] of Object.entries({url, note, client, context})) if (value != null) form.append(key, value);
  form.append('deviceName', deviceName); form.append('deviceModel', deviceModel); form.append('capturedAt', capturedAt);
  if (shortcutVersion != null) form.append('shortcutVersion', shortcutVersion);
  for (const [key, value] of Object.entries(location ?? {})) form.append(key, value);
  return form;
}
// What an app sends: no recording, no Shortcut version, and its own client label.
export const itemForm = (fields) => captureForm({audio: null, shortcutVersion: null, client: 'ios/1.0 (1)', ...fields});
export const BROOKLYN = {latitude: '40.678178', longitude: '-73.944158', locationCity: 'Brooklyn', locationState: 'NY', locationName: '123 Example St'};

export function fixture({transcribe = async () => 'Remind me to book the vet for Pepe next week.', summarize = async () => 'Book vet for Pepe', format, gateway, guard, config, importHealth, slack: poster} = {}) {
  const root = mkdtempSync(join(tmpdir(), 'voice-intake-'));
  const posts = [], updates = [], calls = [], logs = [];
  const slack = {
    post: async (args) => { posts.push(args); return {channelId: 'C0INBOX', ts: `1793.${posts.length}`}; },
    update: async (args) => { updates.push(args); return {channelId: args.channelId, ts: args.ts}; },
  };
  const intake = new VoiceIntake({
    store: new Store(join(root, 'captures.sqlite3')), slack: poster ?? slack, transcribe, guard, summarize, format, importHealth,
    gateway: gateway ?? (async (method, params) => { calls.push([method, params]); return {runId: params.idempotencyKey, status: 'accepted'}; }),
    config: {agentId: 'liv', privateOrigin: 'https://os.example.test', ...config},
    evidenceRoot: join(root, 'evidence'), requestsDir: join(root, 'requests'), now: () => NOW, log: (entry) => logs.push(entry),
  });
  return {root, intake, posts, updates, calls, logs};
}
