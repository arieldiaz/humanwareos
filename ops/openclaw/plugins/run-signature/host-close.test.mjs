import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import test from 'node:test';
import {ThreadLifecycle} from './lifecycle.mjs';
import {closeThreadTool, registerHostClose, wakeRoute} from './host-close.mjs';
import {interruptedRuns, recordRunLifecycle, threadClosed} from './plugin-runtime.mjs';
import {formatCloseReport, loadSlackThreadSnapshot} from './close-report.mjs';
import {exportSlackThread, runSessionRecords, sessionRecordsScript} from './session-record.mjs';
import {mkdir, mkdtemp, readdir, rm, writeFile} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {execFileSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';

const manifest = JSON.parse(await readFile(new URL('./openclaw.plugin.json', import.meta.url)));
const params = {sessionKey: 'agent:max:slack:channel:c123:thread:1790050400.000001', runId: 'r1'};
const route = {channel: 'C123', threadId: '1790050400.000001'};

function fixture() {
  const order = [], reports = [];
  const runtime = new ThreadLifecycle({
    record: async turn => {order.push(`record:${turn.status}`);},
    report: async turn => {order.push('report'); reports.push(turn);},
  });
  return {order, reports, runtime};
}
const WORDS = {summary: 'Asked to fix the build; fixed and merged.', technical: 'Repo o/r, PR 142; `npm test` passes.', followUps: ['watch the deploy']};
const toolContext = {messageChannel: 'slack', sessionKey: params.sessionKey, agentAccountId: 'max', senderIsOwner: true, assertInvocationCurrent: () => {}};

test('the plugin no longer configures an owner principal', () => {
  assert.equal(manifest.configSchema.properties.ownerUserId, undefined);
  assert.deepEqual(manifest.contracts.tools, ['start_work_thread', 'close_thread', 'set_thread_status', 'switch_model']);
});

test('owner close during a run records closure and posts the report without a root reaction', async () => {
  const f = fixture();
  await f.runtime.start(params);
  const result = await closeThreadTool(toolContext, {lifecycle: f.runtime}).execute('call', WORDS);
  assert.equal(result.isError, undefined);
  assert.match(result.content[0].text, /The close report is your reply to the owner: end the turn with exactly NO_REPLY/);
  assert.deepEqual(f.order, ['record:working', 'record:closed', 'report']);
  await f.runtime.end(params);
  assert.deepEqual(f.order.slice(3), [], 'in-process, the close is the latest event, so the run end records nothing');
  assert.deepEqual(f.reports[0].route, route);
});

test('close needs no in-memory run: a tool answered elsewhere, or after a restart, still closes', async () => {
  const f = fixture();
  const result = await closeThreadTool(toolContext, {lifecycle: f.runtime}).execute('call', WORDS);
  assert.equal(result.isError, undefined);
  assert.deepEqual(f.order, ['record:closed', 'report']);
  await f.runtime.end(params);
  assert.deepEqual(f.order.slice(2), [], 'an unknown run end is ignored');
});

test('the runtime owner bit is not consulted: external-harness runs always carry senderIsOwner=false', async () => {
  const f = fixture();
  for (const context of [{...toolContext, senderIsOwner: false}, (({senderIsOwner, ...rest}) => rest)(toolContext)]) {
    assert.equal((await closeThreadTool(context, {lifecycle: f.runtime}).execute('call', WORDS)).isError, undefined);
  }
  assert.equal(f.reports.length, 2);
});

test('a stale invocation is refused before closure is recorded', async () => {
  const f = fixture();
  await f.runtime.start(params);
  const result = await closeThreadTool({...toolContext, assertInvocationCurrent: () => { throw new Error('stale invocation'); }}, {lifecycle: f.runtime}).execute('call', WORDS);
  assert.equal(result.isError, true);
  assert.match(result.content[0].text, /stale invocation/);
  await f.runtime.end(params);
  assert.deepEqual(f.order, ['record:working', 'record:act']);
});

test('closure uses the delivery route when the harness session key is not the Slack thread', async () => {
  const f = fixture();
  await f.runtime.start(params);
  const harnessContext = {...toolContext, sessionKey: 'agent:max:acp:claude-cli:session-1', nativeChannelId: 'C123', deliveryContext: {channel: 'slack', to: 'channel:C123', threadId: route.threadId}};
  assert.equal((await closeThreadTool(harnessContext, {lifecycle: f.runtime}).execute('call', WORDS)).isError, undefined);
  await f.runtime.end(params);
  assert.deepEqual(f.order, ['record:working', 'record:closed', 'report']);
});

test('the tool exists only on Slack thread sessions', () => {
  const f = fixture();
  assert.equal(closeThreadTool({...toolContext, messageChannel: 'webchat'}, {lifecycle: f.runtime}), undefined);
  assert.equal(closeThreadTool({...toolContext, sessionKey: 'agent:max:slack:direct:u1'}, {lifecycle: f.runtime}), undefined);
});

test('no close without a request: a run that never calls close_thread ends in act', async () => {
  const f = fixture();
  await f.runtime.start(params); await f.runtime.end(params);
  assert.deepEqual(f.order, ['record:working', 'record:act']);
});

test('closed is soft: the next admitted run records normally and the thread can be closed again', async () => {
  const f = fixture();
  await closeThreadTool(toolContext, {lifecycle: f.runtime}).execute('call', WORDS);
  await f.runtime.start({...params, runId: 'r2'});
  await f.runtime.end({...params, runId: 'r2'});
  await closeThreadTool(toolContext, {lifecycle: f.runtime}).execute('call', WORDS);
  assert.equal(f.reports.length, 2);
});

test('an older run ending after a newer one started cannot overwrite newer lifecycle evidence', async () => {
  const f = fixture();
  await f.runtime.start(params);
  await f.runtime.start({...params, runId: 'r2'});
  await f.runtime.end(params);
  assert.deepEqual(f.order, ['record:working', 'record:working']);
});

const liv = 'agent:liv:slack:channel:c123:thread:1790050400.000001';

test('the other agent\'s short run ending cannot settle the root while a run is still live', async () => {
  const f = fixture();
  await f.runtime.start({sessionKey: liv, runId: 'l1'});
  await f.runtime.start(params);  // Max's run starts later and is the newer one
  await f.runtime.end(params);
  assert.deepEqual(f.order, ['record:working', 'record:working']);
  await f.runtime.end({sessionKey: liv, runId: 'l1'});  // Liv's run, started first, is the last to end
  assert.deepEqual(f.order, ['record:working', 'record:working', 'record:act']);
});

test('both agents answering one message settle the root once, when the last one ends', async () => {
  const f = fixture();
  await f.runtime.start({sessionKey: liv, runId: 'l1'});
  await f.runtime.start(params);
  await f.runtime.end({sessionKey: liv, runId: 'l1'});
  assert.deepEqual(f.order.filter(entry => entry === 'record:act'), []);
  await f.runtime.end(params);
  assert.deepEqual(f.order.filter(entry => entry === 'record:act'), ['record:act']);
});

test('one agent\'s run never replaces the other\'s, but its own newer run replaces its older one', async () => {
  const f = fixture();
  await f.runtime.start({sessionKey: liv, runId: 'l1'});
  await f.runtime.start({sessionKey: liv, runId: 'l2'});  // l1 never ends
  await f.runtime.start(params);
  assert.deepEqual(f.runtime.running('slack:C123:1790050400.000001').map(turn => turn.runId), ['l2', 'r1']);
  await f.runtime.end(params);
  await f.runtime.end({sessionKey: liv, runId: 'l2'});
  assert.equal(f.order.at(-1), 'record:act');
});

test('a run that compacts its session first is admitted once, as itself', async () => {
  const f = fixture();
  await f.runtime.start({...params, runId: 'r1:compaction:cmp-1'});
  await f.runtime.start(params);
  assert.deepEqual(f.runtime.running('slack:C123:1790050400.000001').map(turn => turn.runId), ['r1']);
  await f.runtime.end(params);
  assert.deepEqual(f.order, ['record:working', 'record:act']);
});

test('a close stays closed when a run that began before it ends afterwards', async () => {
  const f = fixture();
  await f.runtime.start({sessionKey: liv, runId: 'l1'});
  await f.runtime.close({route, sessionKey: params.sessionKey, accountId: 'max', summaries: WORDS});
  await f.runtime.end({sessionKey: liv, runId: 'l1'});
  assert.deepEqual(f.order, ['record:working', 'record:closed', 'report']);
  await f.runtime.start({sessionKey: liv, runId: 'l2'});
  await f.runtime.end({sessionKey: liv, runId: 'l2'});
  assert.deepEqual(f.order.slice(-2), ['record:working', 'record:act']);
});

// A stand-in for session_records.py: the same step bookkeeping, in memory.
const LEDGER_USAGE = {amount: 1.5, reports: 2, unavailable: 0, tokens: {input: 10, cacheRead: 90, cacheWrite1h: 0, output: 4, total: 104}};
function fakeRecords({writes = []} = {}) {
  const calls = [], state = {};
  const records = async (dataRoot, args, {input} = {}) => {
    const payload = input ? JSON.parse(input) : undefined;
    calls.push({command: args[0], session: args.at(-1), dataRoot, steps: Object.keys(payload?.steps ?? {}), payload});
    if (args[0] === 'write') return writes.shift()?.promise;
    if (payload.retry && !state.close) throw new Error('no close to retry');
    if (!payload.retry && state.close?.closeId !== payload.closeId) state.close = {closeId: payload.closeId, closedAt: payload.closedAt, steps: {}};
    for (const [name, value] of Object.entries(payload.summaries ?? {})) state.close[name] ??= value;
    for (const [name, step] of Object.entries(payload.steps)) {
      if (state.close.steps[name]?.status !== 'ok') state.close.steps[name] = step.error ? {status: 'failed', error: step.error} : {status: 'ok'};
    }
    return JSON.stringify({folder: '/data/x', close: structuredClone(state.close), ...('capture' in payload.steps ? {usage: LEDGER_USAGE} : {})});
  };
  return {records, calls, state};
}

async function host({slack, records, dataRoot = '/nonexistent', interruptedRuns, threadClosed, ledger = [], recordRunLifecycle = async entry => { ledger.push(entry); }}) {
  const hooks = new Map(), faults = [];
  const lifecycle = registerHostClose({config: {channels: {slack: {accounts: {}}}}, on: (name, fn) => hooks.set(name, fn), registerTool() {}}, {
    isExcludedChannel: () => false,
    recordRunLifecycle,
    interruptedRuns,
    threadClosed,
    appendFaultJournal: async entry => faults.push(entry),
    resolveDataRoot: () => dataRoot,
    resolveSlackRuntimeModule: () => new URL('./host-close.test-accounts.mjs', import.meta.url).pathname,
    slackApi: slack,
    records,
  });
  return {hooks, faults, lifecycle};
}

function fakeSlack({repliesError, postErrors = 0} = {}) {
  const order = [], posts = [];
  const slack = async (method, token, body) => {
    order.push(method);
    if (method === 'conversations.replies') {
      if (repliesError) throw new Error(repliesError);
      return {messages: [{ts: route.threadId, text: 'please fix', user: 'U1'}, {ts: '1790050401.000001', text: 'done', bot_id: 'B1'}]};
    }
    if (postErrors-- > 0) throw new Error('slack chat.postMessage failed: channel_not_found');
    posts.push(body.text);
    return {ok: true};
  };
  return {slack, order, posts};
}

const deferred = () => { let resolve; const promise = new Promise(done => { resolve = done; }); return {promise, resolve}; };
const settle = () => new Promise(done => setImmediate(done));

test('a run end starts one detached write and coalesces the ends that arrive while it runs into one more', async () => {
  const writes = [deferred(), deferred()];
  const fake = fakeRecords({writes: [...writes]});
  const {hooks} = await host({slack: fakeSlack().slack, records: fake.records});
  for (const runId of ['r1', 'r2', 'r3']) await hooks.get('agent_end')({sessionKey: params.sessionKey, runId}, {});
  await settle();
  assert.deepEqual(fake.calls.map(call => [call.command, call.session, call.dataRoot]), [['write', 'slack:C123:1790050400.000001', '/nonexistent']],
    'the write goes to the configured data root');
  writes[0].resolve('{}');
  await settle();
  assert.equal(fake.calls.length, 2, 'exactly one more write for the ends that came in meanwhile');
  assert.equal(fake.calls[1].dataRoot, '/nonexistent', 'the owed write keeps the data root');
  writes[1].resolve('{}');
  await settle();
  assert.equal(fake.calls.length, 2);
  await hooks.get('agent_end')({sessionKey: 'agent:max:cron:nightly', runId: 'r4'}, {});
  await settle();
  assert.deepEqual(fake.calls.at(-1).session, 'agent:max:cron:nightly', 'every session is captured, not only Slack threads');
});

test('a failed run-end write is journaled and never reaches the run', async () => {
  const {hooks, faults} = await host({slack: fakeSlack().slack, records: async () => { throw new Error('python3 missing'); }});
  await hooks.get('agent_end')({sessionKey: params.sessionKey, runId: 'r1'}, {});
  await settle();
  assert.match(faults[0].reason, /Session record slack:C123:1790050400.000001: python3 missing/);
});

test('close runs every step in order and records each one', async (t) => {
  const dataRoot = await mkdtemp(join(tmpdir(), 'seal-'));
  t.after(() => rm(dataRoot, {recursive: true, force: true}));
  const fake = fakeRecords(), slack = fakeSlack();
  const {lifecycle, faults} = await host({slack: slack.slack, records: fake.records, dataRoot});
  assert.deepEqual(await lifecycle.close({route, sessionKey: params.sessionKey, accountId: 'max', summaries: WORDS}), []);
  assert.deepEqual(fake.calls.map(call => call.steps), [['capture'], ['slackThread', 'summary'], ['ledger', 'post']]);
  assert.deepEqual(fake.calls[0].payload.summaries, WORDS, 'the writer gets both summaries and the follow-ups with the first step');
  assert.deepEqual(slack.order, ['conversations.replies', 'chat.postMessage']);
  assert.equal(fake.calls[1].payload.steps.slackThread.data.messageCount, 2);
  assert.match(fake.calls[1].payload.steps.summary.text, /^\*\*Session closed\*\* · 1m · 2 msgs\nAsked to fix the build; fixed and merged\.\n- Tokens: .*\n- Follow-up: watch the deploy$/, 'summary.md is the summary, then the statistics');
  assert.equal(slack.posts[0], '*Session closed* · 1m · 2 msgs\nAsked to fix the build; fixed and merged.\n• Tokens: 100 in (90% cached) · 4 out · $1.50 API list-price equivalent\n• Follow-up: watch the deploy');
  assert.match(fake.calls[1].payload.steps.summary.text, /- Tokens: 100 in \(90% cached\) · 4 out · \$1\.50 API list-price equivalent\n/, 'tokens and cost come from the ledger usage the capture step returned');
  assert.equal(fake.calls[2].payload.closeId, fake.calls[0].payload.closeId);
  assert.ok(Object.values(fake.state.close.steps).every(step => step.status === 'ok'));
  assert.doesNotMatch(slack.posts[0], /Not saved/);
  const [day] = await readdir(join(dataRoot, 'evidence/sessions/events'));
  const completed = JSON.parse(await readFile(join(dataRoot, 'evidence/sessions/events', day), 'utf8'));
  assert.deepEqual([completed.kind, completed.summary, completed.details.followUps], ['session.completed', WORDS.summary, WORDS.followUps]);
  const [status, queued] = (await readFile(join(dataRoot, 'operations/slack-notion-sync/commands.jsonl'), 'utf8')).trim().split('\n').map(line => JSON.parse(line));
  assert.deepEqual([status.status, status.channelId, status.messageTs, status.requestedBy, status.kind], ['✅ Closed', 'C123', '1790050400.000001', 'max', undefined], 'the close the owner asked for sets the root status');
  assert.deepEqual([queued.kind, queued.session, queued.closeId, queued.folder, queued.channelId], ['seal', 'slack:C123:1790050400.000001', fake.state.close.closeId, '/data/x', 'C123']);
  assert.equal(fake.state.close.steps.notion, undefined, 'the projector records step f itself');
  assert.deepEqual(faults, []);
});

test('a failing Slack export still writes the summary, still posts the report, and names the failed step', async () => {
  const fake = fakeRecords(), slack = fakeSlack({repliesError: 'slack conversations.replies failed: missing_scope'});
  const {lifecycle, faults} = await host({slack: slack.slack, records: fake.records});
  const failed = await lifecycle.close({route, sessionKey: params.sessionKey, accountId: 'max'});
  assert.equal(fake.state.close.steps.slackThread.status, 'failed');
  assert.equal(fake.state.close.steps.summary.status, 'ok');
  assert.equal(fake.state.close.steps.post.status, 'ok');
  assert.equal(slack.posts.length, 1);
  assert.match(slack.posts[0], /• Not saved: Slack export, ledger event\. Say "finish closing" to retry\.$/);
  assert.deepEqual(failed.map(line => line.split(' (')[0]), ['Slack export', 'ledger event', 'Notion entry'], 'the ledger and the Notion queue fail too: /nonexistent');
  assert.match(faults[0].reason, /Close steps failed: Slack export \(.*missing_scope\)/);
});

test('a failed post falls back to one short line, and a retry completes only what is missing', async (t) => {
  const dataRoot = await mkdtemp(join(tmpdir(), 'seal-'));
  t.after(() => rm(dataRoot, {recursive: true, force: true}));
  const fake = fakeRecords(), slack = fakeSlack({postErrors: 1});
  const {lifecycle} = await host({slack: slack.slack, records: fake.records, dataRoot});
  const failed = await lifecycle.close({route, sessionKey: params.sessionKey, accountId: 'max', summaries: WORDS});
  assert.deepEqual(failed.map(line => line.split(' (')[0]), ['close report post']);
  assert.match(slack.posts[0], /^Session closed, but the close report could not be posted \(.*channel_not_found\)\.$/);
  const first = structuredClone(fake.state.close);
  fake.calls.length = 0;
  assert.deepEqual(await lifecycle.close({route, sessionKey: params.sessionKey, accountId: 'max', retry: true,
    summaries: {summary: 'A second wording.', technical: 'Other.', followUps: []}}), []);
  assert.deepEqual(fake.calls.map(call => call.steps), [['capture'], ['post']], 'no re-export, no rewrite, no second ledger event');
  const commands = (await readFile(join(dataRoot, 'operations/slack-notion-sync/commands.jsonl'), 'utf8')).trim().split('\n');
  assert.equal(commands.length, 4, 'the closed status and the Notion entry are queued again until the projector records the entry');
  assert.equal(fake.calls[0].payload.retry, true);
  assert.equal(fake.state.close.closeId, first.closeId);
  assert.equal(slack.posts.length, 2);
  assert.match(slack.posts[1], /^\*Session closed\* · 1m · 2 msgs\nAsked to fix the build; fixed and merged\.\n[^]*• Follow-up: watch the deploy$/, 'the retry posts what the first attempt recorded');
});

test('with the real writer, a close writes both summaries into a folder that verifies, and a retry repeats nothing', async (t) => {
  const root = await mkdtemp(join(tmpdir(), 'close-e2e-')), dataRoot = join(root, 'data');
  t.after(() => rm(root, {recursive: true, force: true}));
  // The writer's own test fixture: an OpenClaw store with one Slack thread session that owns a Claude CLI transcript.
  const tests = fileURLToPath(new URL('../../../session-records/tests', import.meta.url));
  execFileSync('python3', ['-c', 'import sys; sys.path.insert(0, sys.argv[1]); import test_session_records as T; T.Fixture(sys.argv[2])', tests, root]);
  const stores = ['--openclaw-state', join(root, 'openclaw'), '--claude-root', join(root, 'claude'), '--codex-home', join(root, 'codex'), '--cursor-root', join(root, 'cursor')];
  const records = (data, args, options) => runSessionRecords(data, [...stores, ...args], options);
  const posts = [], thread = '1795176000.000100';
  let postErrors = 1;
  const slack = async (method, token, body) => {
    if (method === 'conversations.replies') return {messages: [{ts: thread, text: 'please fix', user: 'U1'}, {ts: '1795176060.000100', text: 'done', bot_id: 'B1'}]};
    if (postErrors-- > 0) throw new Error('slack chat.postMessage failed: ratelimited');
    posts.push(body.text);
    return {ok: true};
  };
  const {lifecycle} = await host({slack, records, dataRoot});
  const turn = {route: {channel: 'C1', threadId: thread}, sessionKey: `agent:liv:slack:channel:c1:thread:${thread}`, accountId: 'liv'};
  assert.deepEqual((await lifecycle.close({...turn, summaries: WORDS})).map(line => line.split(' (')[0]), ['close report post']);
  const folder = join(dataRoot, `evidence/sessions/2026/11/slack-C1-${thread}`);
  const files = async () => Object.fromEntries(await Promise.all(['summary.md', 'technical.md', 'slack-thread.json', 'transcript.jsonl'].map(async name => [name, await readFile(join(folder, name), 'utf8')])));
  const completions = async () => (await Promise.all((await readdir(join(dataRoot, 'evidence/sessions/events'))).map(day => readFile(join(dataRoot, 'evidence/sessions/events', day), 'utf8'))))
    .join('').split('\n').filter(line => line.includes('"session.completed"')).map(line => JSON.parse(line));
  const first = await files();
  assert.equal(first['summary.md'], `**Session closed** · 1m · 2 msgs\n${WORDS.summary}\n- Tokens: usage unavailable\n- Follow-up: watch the deploy\n`);
  assert.equal(first['technical.md'], `${WORDS.technical}\n`);
  assert.match(first['transcript.jsonl'], /"source":"claude"[^\n]*"toolCalls":\[\{"id":"x","name":"Read"/, 'the normalized transcript holds the CLI harness tool calls');
  assert.deepEqual((await completions()).map(event => [event.summary, event.details.followUps]), [[WORDS.summary, WORDS.followUps]]);

  assert.deepEqual(await lifecycle.close({...turn, retry: true, summaries: {summary: 'A second wording.', technical: 'Other.', followUps: ['other']}}), []);
  assert.deepEqual(await files(), first, 'no file is rewritten');
  assert.equal((await completions()).length, 1, 'no second ledger event');
  assert.equal(posts.length, 2, 'the fallback line, then the report once');
  assert.equal(posts[1], `*Session closed* · 1m · 2 msgs\n${WORDS.summary}\n• Tokens: usage unavailable\n• Follow-up: watch the deploy`, 'the retry posts the words the first attempt recorded');
  const close = JSON.parse(await readFile(join(folder, 'close.json'), 'utf8'));
  assert.deepEqual([close.summary, close.technical, close.followUps], [WORDS.summary, WORDS.technical, WORDS.followUps]);
  // The projector records the Notion step; then every step is ok and the folder verifies.
  await records(dataRoot, ['seal', '--session', `slack:C1:${thread}`], {input: JSON.stringify({closeId: close.closeId, steps: {notion: {pageId: 'page-1'}}})});
  assert.equal(await records(dataRoot, ['verify', folder]), `ok slack-C1-${thread}\n`);
});

test('a retry with no earlier close says so instead of posting', async () => {
  const slack = fakeSlack();
  const {lifecycle} = await host({slack: slack.slack, records: fakeRecords().records});
  const failed = await lifecycle.close({route, sessionKey: params.sessionKey, accountId: 'max', retry: true});
  assert.match(failed[0], /close sequence \(.*no close to retry\)/);
  assert.deepEqual(slack.posts, []);
});

// One post per close: the agent stays silent whenever the posted report already says everything, and speaks only
// for what the thread cannot show.
test('the tool tells the agent which close steps failed, and to speak only when the thread does not say so', async () => {
  let failed = ['Slack export (missing_scope)'];
  const tool = closeThreadTool(toolContext, {lifecycle: {close: async () => failed}});
  const said = async (words = WORDS) => (await tool.execute('call', words)).content[0].text;
  assert.match(await said(), /failed: Slack export \(missing_scope\)\. The close report is your reply to the owner and names the failure: end the turn with exactly NO_REPLY/);
  for (const unposted of ['close report post (channel_not_found)', 'close sequence (no data root)']) {
    failed = ['Slack export (missing_scope)', unposted];
    assert.match(await said(), /The close report did not post: put the complete answer to the owner's message in your final response/);
  }
  failed = ['Notion entry (EACCES)'];
  assert.match(await said(), /failed: Notion entry \(EACCES\)\. The thread does not say this: your final response is one plain line/, 'the Notion queue fails after the post');
  for (failed of [[], ['Slack export (missing_scope)']]) {
    const retried = await said({...WORDS, retry: true});
    assert.match(retried, /^Closed[:,] .*one plain line/, 'a retry answers "finish closing", which no report does');
    assert.doesNotMatch(retried, /NO_REPLY/);
  }
  assert.equal(tool.parameters.properties.retry.type, 'boolean');
  assert.match(tool.description, /never while a decision is open with the owner/);
  assert.match(tool.parameters.properties.followUps.description, /needs no decision from the owner/);
});

test('the closing agent writes both summaries: the tool preserves readable Markdown and cleans the follow-up list', async () => {
  const closes = [];
  const tool = closeThreadTool(toolContext, {lifecycle: {close: async turn => { closes.push(turn); return []; }}});
  assert.deepEqual(tool.parameters.required, ['summary', 'technical']);
  for (const missing of [undefined, {}, {summary: 'Done.'}, {technical: 'PR 1.'}, {summary: '  ', technical: 'PR 1.'}, {summary: 7, technical: 'PR 1.'}]) {
    const refused = await tool.execute('call', missing);
    assert.equal(refused.isError, true);
    assert.match(refused.content[0].text, /needs both summary and technical; nothing was closed/);
  }
  assert.deepEqual(closes, [], 'nothing is recorded without them');
  await tool.execute('call', {summary: ' Asked for X.\n\nDid X. ', technical: '- repo r\n- PR 1\n', followUps: [' rerun the backup ', '', 3]});
  assert.deepEqual(closes[0].summaries, {summary: 'Asked for X.\n\nDid X.', technical: '- repo r\n- PR 1', followUps: ['rerun the backup']});
  await tool.execute('call', {summary: 'Done.', technical: 'PR 1.'});
  assert.deepEqual(closes[1].summaries.followUps, []);
});

test('the Slack export collects every page and lists files without downloading them', async () => {
  const calls = [];
  const pages = [
    {messages: [{ts: '1.000001', text: 'root', files: [{id: 'F1', name: 'a.png', size: 9, url_private: 'https://files/a.png', thumb_64: 'x'}]}],
     has_more: true, response_metadata: {next_cursor: 'next'}},
    {messages: [{ts: '2.000001'}, {ts: '3.000001'}], has_more: false},
  ];
  const thread = await exportSlackThread({channel: 'C123', threadId: '1.000001', latest: '9.000001', token: 'token',
    call: async (method, token, body) => { calls.push(body); return pages[calls.length - 1]; }});
  assert.equal(thread.messageCount, 3);
  assert.deepEqual(calls.map(body => [body.cursor, body.limit]), [[undefined, 200], ['next', 200]]);
  assert.deepEqual(thread.files, [{messageTs: '1.000001', id: 'F1', name: 'a.png', size: 9, url_private: 'https://files/a.png'}]);
});

test('the record writer runs session_records.py beside the plugin and surfaces its failure', async (t) => {
  const dataRoot = await mkdtemp(join(tmpdir(), 'records-'));
  t.after(() => rm(dataRoot, {recursive: true, force: true}));
  assert.equal(await runSessionRecords(dataRoot, ['index']), '');
  await assert.rejects(runSessionRecords(dataRoot, ['seal', '--session', 'slack:C1:1.1'], {input: '{"retry": true}'}), /session_records seal exited 1: ValueError: no close to retry/);
});

test('the close report line comes from the ledger: Fable 1-hour cache writes priced, a worker rolled in, an unpriced report counted', async (t) => {
  const dataRoot = await mkdtemp(join(tmpdir(), 'ledger-usage-'));
  t.after(() => rm(dataRoot, {recursive: true, force: true}));
  const session = 'slack:C1:1.1', worker = 'openclaw:liv:worker-1', fable = 'claude-cli/claude-fable-5-2';
  const report = (id, logicalSessionId, model, tokens) => ({schemaVersion: 3, id, ts: '2026-11-20T12:30:00Z', kind: 'usage.cost', logicalSessionId, runId: id,
    sourceRef: {type: 'raw', id}, cost: {usageId: id, model, tokens}});
  await mkdir(join(dataRoot, 'evidence/sessions/events'), {recursive: true});
  await writeFile(join(dataRoot, 'evidence/sessions/events/2026-11-20.jsonl'), [
    report('a', session, fable, {input: 1000000, output: 100000, cacheRead: 10000000, cacheWrite: 0, cacheWrite1h: 2000000}),
    report('b', session, 'mystery-model', {input: 1000, output: 100, cacheRead: 0, cacheWrite: 0}),
    report('c', worker, fable, {input: 500000, output: 50000, cacheRead: 5000000, cacheWrite: 0}),
    {schemaVersion: 3, id: 'spawn', ts: '2026-11-20T12:20:00Z', kind: 'run.spawned', logicalSessionId: session, runId: 'c', sourceRef: {type: 'raw', id: 'spawn'},
     run: {childRunId: 'c', childSessionId: worker, parentSessionId: session, rootSessionId: session}},
  ].map(event => JSON.stringify(event)).join('\n') + '\n');
  const {usage} = JSON.parse(await runSessionRecords(dataRoot, ['seal', '--session', session], {input: JSON.stringify({closeId: 'c1', closedAt: '2026-11-20T13:00:00Z', steps: {capture: {}}})}));
  assert.match(formatCloseReport({usage}), /\n- Tokens: 18\.5M in \(81% cached\) · 150k out · \$53\.00 API list-price equivalent; 1 of 3 usage reports unpriced\n/);
});

test('large thread snapshots page with a cursor and fail closed without one', async () => {
  const calls = [];
  const pages = [
    {messages: [{ts: '1.000001'}, {ts: '2.000001'}], has_more: true, response_metadata: {next_cursor: 'next'}},
    {messages: [{ts: '3.000001'}, {ts: '5.000001'}], has_more: false, response_metadata: {next_cursor: ''}},
  ];
  const messages = await loadSlackThreadSnapshot({channel: 'C123', threadId: '1.000001', latest: '4.000001', token: 'token', call: async (method, token, body) => {
    calls.push(body); return pages[calls.length - 1];
  }});
  assert.deepEqual(messages.map(message => message.ts), ['1.000001', '2.000001', '3.000001']);
  assert.equal(calls[1].cursor, 'next');
  await assert.rejects(loadSlackThreadSnapshot({channel: 'C123', threadId: '1.000001', latest: '4.000001', token: 'token',
    call: async () => ({messages: [], has_more: true, response_metadata: {}})}), /continuation cursor/);
});

test('the writer is the active build\'s, found from the configured plugin path, not from the private copy the gateway runs', () => {
  const loaded = '/runtime-root/gateway-code/0123456789abcdef/plugins/run-signature';
  assert.equal(sessionRecordsScript({plugins: {load: {paths: ['/elsewhere/voice-slack', loaded]}}}),
    '/runtime-root/current/framework/ops/session-records/session_records.py');
  assert.match(sessionRecordsScript({}), /ops\/session-records\/session_records\.py$/);
});

// The root status the host queued for the projector, oldest first.
async function statusHost(t, options = {}) {
  const dataRoot = await mkdtemp(join(tmpdir(), 'status-'));
  t.after(() => rm(dataRoot, {recursive: true, force: true}));
  const ledger = [];
  const hosted = await host({slack: fakeSlack().slack, records: fakeRecords().records, dataRoot, ledger, ...options});
  await hosted.hooks.get('gateway_start')({}, {getCron: () => ({list: async () => []})});
  const queued = async () => (await readFile(join(dataRoot, 'operations/slack-notion-sync/commands.jsonl'), 'utf8').catch(() => ''))
    .split('\n').filter(Boolean).map(line => JSON.parse(line));
  const run = async (runId = 'r1') => {
    await hosted.hooks.get('llm_input')({sessionKey: params.sessionKey, runId}, {});
    await hosted.hooks.get('agent_end')({sessionKey: params.sessionKey, runId}, {});
  };
  const cron = jobs => hosted.hooks.get('cron_reconciled')({reason: 'reload'}, {getCron: () => ({list: async () => jobs})});
  return {...hosted, ledger, queued, run, cron};
}
const wake = (nextRunAtMs, job = {sessionTarget: `session:${params.sessionKey}`}) => ({id: 'j1', enabled: true, state: {nextRunAtMs}, ...job});

test('a run queues working at its start and act at its end, after the ledger record', async (t) => {
  const f = await statusHost(t);
  await f.run();
  assert.deepEqual(f.ledger.map(entry => entry.status), ['working', 'act']);
  assert.deepEqual((await f.queued()).map(({id, channelId, messageTs, status, requestedBy}) => [id, channelId, messageTs, status, requestedBy]), [
    ['status-command:slack:C123:1790050400.000001:r1:working', 'C123', '1790050400.000001', '🔄 Working', 'max'],
    ['status-command:slack:C123:1790050400.000001:r1:act', 'C123', '1790050400.000001', '✋ Act', 'max'],
  ]);
  assert.deepEqual(f.faults, []);
});

test('a run that ends with a wake pending for its thread leaves the root scheduled', async (t) => {
  const f = await statusHost(t);
  await f.cron([wake(Date.now() + 60_000)]);
  await f.run('r1');
  await f.cron([wake(Date.now() - 1_000), wake(Date.now() + 60_000, {sessionTarget: 'isolated'}), {...wake(Date.now() + 60_000), enabled: false}]);
  await f.run('r2');
  await f.cron([wake(Date.now() + 60_000, {sessionTarget: 'isolated', delivery: {to: 'channel:C123', threadId: '1790050400.000001'}})]);
  await f.run('r3');
  assert.deepEqual((await f.queued()).filter((_, index) => index % 2).map(command => command.status), ['🗓️ Scheduled', '✋ Act', '🗓️ Scheduled']);
});

// The job shapes OpenClaw's scheduler lists: a time schedule (at, every, cron), a trigger script on a time schedule,
// or a watcher (stream, event, on-exit) that has no next run.
test('job shape decides the resting status: a condition gates the wake, a time only schedules it', async (t) => {
  const f = await statusHost(t);
  const at = Date.now() + 60_000, target = {sessionTarget: `session:${params.sessionKey}`};
  const cases = [
    [[wake(at, {...target, schedule: {kind: 'every', everyMs: 60_000}})], '🗓️ Scheduled'],
    [[wake(at, {...target, schedule: {kind: 'cron', expr: '0 9 * * *'}})], '🗓️ Scheduled'],
    [[wake(at, {...target, schedule: {kind: 'cron', expr: '* * * * *'}, trigger: {script: 'check.sh'}})], '🚧 Waiting'],
    [[wake(undefined, {...target, schedule: {kind: 'stream', command: ['tail']}})], '🚧 Waiting'],
    [[wake(undefined, {...target, schedule: {kind: 'event'}})], '🚧 Waiting'],
    [[wake(at, {...target, schedule: {kind: 'at', at: 'later'}}), wake(undefined, {...target, schedule: {kind: 'stream', command: ['tail']}})], '🚧 Waiting'],
    [[], '✋ Act'],
    [[{...wake(undefined, {...target, schedule: {kind: 'stream', command: ['tail']}}), enabled: false}], '✋ Act'],
    [[wake(Date.now() - 1_000, {...target, schedule: {kind: 'every', everyMs: 60_000}})], '✋ Act'],
    [[wake(undefined, {sessionTarget: 'isolated', schedule: {kind: 'stream', command: ['tail']}})], '✋ Act'],
  ];
  for (const [index, [jobs, expected]] of cases.entries()) {
    await f.cron(jobs);
    await f.run(`r${index}`);
    assert.equal((await f.queued()).at(-1).status, expected, JSON.stringify(jobs));
  }
});

test('a scheduler that cannot be read is journaled and the thread returns to the human', async (t) => {
  const f = await statusHost(t);
  await f.hooks.get('cron_reconciled')({reason: 'reload'}, {getCron: () => ({list: async () => { throw new Error('store locked'); }})});
  await f.run();
  assert.equal((await f.queued()).at(-1).status, '✋ Act');
  assert.match(f.faults[0].reason, /Scheduled status for slack:C123:1790050400.000001: store locked/);
});

// A gateway can hold more than one instance of this plugin, and the scheduler is handed only to the one that
// receives the gateway hooks. A run that ends in another instance must still see its pending wake.
test('the instance that ends a run reads the scheduler another instance was handed', async (t) => {
  const gateway = await statusHost(t), runs = await statusHost(t);
  await gateway.hooks.get('gateway_start')({}, {getCron: () => ({list: async () => [wake(Date.now() + 60_000, {sessionTarget: 'current', sessionKey: params.sessionKey})]})});
  await runs.run();
  assert.equal((await runs.queued()).at(-1).status, '🗓️ Scheduled');
  await gateway.hooks.get('cron_changed')({action: 'finished', jobId: 'j1'}, {getCron: () => ({list: async () => []})});
  await runs.run('r2');
  assert.equal((await runs.queued()).at(-1).status, '✋ Act', 'the newest handle wins, whichever hook brought it');
  assert.deepEqual(runs.faults, []);
});

test('a run that ends in a process with no scheduler handle is journaled, not silently returned to the human', async (t) => {
  const f = await statusHost(t);
  delete globalThis[Symbol.for('humanware.scheduler')];
  await f.run();
  assert.equal((await f.queued()).at(-1).status, '✋ Act');
  assert.match(f.faults[0].reason, /Scheduled status for slack:C123:1790050400.000001: this process holds no scheduler handle/);
});

test('a close answered by another process survives the end of the run that asked for it', async (t) => {
  let closed = false;
  const f = await statusHost(t, {threadClosed: async (_dataRoot, channel, threadId) => closed && channel === 'C123' && threadId === route.threadId});
  await f.hooks.get('llm_input')(params, {});
  closed = true;  // close_thread ran where this process's lifecycle could not see it
  await f.hooks.get('agent_end')(params, {});
  assert.deepEqual(f.ledger.map(entry => entry.status), ['working'], 'no act is recorded over the close');
  assert.deepEqual((await f.queued()).map(command => command.status), ['🔄 Working']);
  closed = false;  // the owner writes again: the new run's working record is now the newest
  await f.run('r2');
  assert.equal((await f.queued()).at(-1).status, '✋ Act', 'a later run reopens the thread as before');
});

// The thread of 2026-12-22: one owner message woke both agents, Max's run began by compacting, and Liv closed
// the thread before Max's first real model call. Both the ledger and the status journal are the real ones.
async function closedThread(t) {
  const dataRoot = await mkdtemp(join(tmpdir(), 'inflight-'));
  t.after(() => rm(dataRoot, {recursive: true, force: true}));
  const instance = () => host({slack: fakeSlack().slack, records: fakeRecords().records, dataRoot, recordRunLifecycle, threadClosed});
  const journal = async (path, pick) => (await readFile(join(dataRoot, path), 'utf8').catch(() => '')).split('\n').filter(Boolean).map(line => JSON.parse(line)).flatMap(pick);
  const ledger = async () => (await Promise.all((await readdir(join(dataRoot, 'evidence/sessions/events'))).sort().map(day =>
    journal(join('evidence/sessions/events', day), event => event.kind === 'lifecycle.set' ? [`${event.agent} ${event.details.lifecycle}`] : [])))).flat();
  const statuses = () => journal('operations/slack-notion-sync/commands.jsonl', command => command.kind ? [] : [command.status]);
  return {instance, ledger, statuses};
}
const max = params.sessionKey, compaction = {sessionKey: max, runId: 'm1:compaction:cmp-1'};

test('a close holds against a run already in flight, and the owner\'s next message reopens the thread', async (t) => {
  const f = await closedThread(t), {hooks, lifecycle} = await f.instance();
  await hooks.get('gateway_start')({}, {getCron: () => ({list: async () => []})});
  await hooks.get('llm_input')({sessionKey: liv, runId: 'l1'}, {});
  await hooks.get('model_call_started')(compaction, {});  // Max's run starts by compacting its session
  await lifecycle.close({route, sessionKey: liv, accountId: 'liv', summaries: WORDS});
  await hooks.get('model_call_started')({sessionKey: max, runId: 'm1'}, {});  // the same run's first real model call
  await hooks.get('agent_end')({sessionKey: liv, runId: 'l1'}, {});
  await hooks.get('agent_end')({sessionKey: max, runId: 'm1'}, {});
  assert.deepEqual(await f.ledger(), ['liv working', 'max working', 'liv closed'], 'the in-flight run records nothing over the close');
  assert.deepEqual(await f.statuses(), ['🔄 Working', '🔄 Working', '✅ Closed'], 'and queues no root status after it');
  await hooks.get('llm_input')({sessionKey: liv, runId: 'l2'}, {});  // the owner writes again
  await hooks.get('agent_end')({sessionKey: liv, runId: 'l2'}, {});
  assert.deepEqual((await f.ledger()).slice(3), ['liv working', 'liv act']);
  assert.deepEqual((await f.statuses()).slice(3), ['🔄 Working', '✋ Act'], 'a run admitted after the close reopens the thread');
});

test('the close holds when another plugin instance answered it, and when the run reports its start again', async (t) => {
  const f = await closedThread(t), runs = await f.instance(), tools = await f.instance();
  await runs.hooks.get('gateway_start')({}, {getCron: () => ({list: async () => []})});
  await runs.hooks.get('llm_input')({sessionKey: liv, runId: 'l1'}, {});
  await runs.hooks.get('llm_input')({sessionKey: max, runId: 'm1'}, {});
  await tools.lifecycle.close({route, sessionKey: liv, accountId: 'liv', summaries: WORDS});
  await runs.hooks.get('model_call_started')({sessionKey: max, runId: 'm1'}, {});  // a later model call of the same run
  await tools.hooks.get('model_call_started')({sessionKey: max, runId: 'm1'}, {});  // or one seen where the run is unknown
  await runs.hooks.get('agent_end')({sessionKey: max, runId: 'm1'}, {});
  await runs.hooks.get('agent_end')({sessionKey: liv, runId: 'l1'}, {});
  assert.deepEqual(await f.ledger(), ['liv working', 'max working', 'liv closed']);
  assert.deepEqual(await f.statuses(), ['🔄 Working', '🔄 Working', '✅ Closed']);
  await tools.hooks.get('llm_input')({sessionKey: max, runId: 'm2'}, {});
  assert.deepEqual((await f.statuses()).slice(3), ['🔄 Working'], 'either agent\'s next run reopens it');
});

// A manual /compact passes no run id, so OpenClaw reports its model call as `<sessionId>:compaction:<id>` and no
// agent_end follows. It is not a run: it must neither reopen a closed thread nor hold a thread working.
const bareCompaction = {sessionKey: liv, sessionId: 'liv-session', runId: 'liv-session:compaction:cmp-1'};

test('a /compact with no run id leaves a closed thread closed', async (t) => {
  const f = await closedThread(t), {hooks, lifecycle} = await f.instance();
  await hooks.get('gateway_start')({}, {getCron: () => ({list: async () => []})});
  await lifecycle.close({route, sessionKey: liv, accountId: 'liv', summaries: WORDS});
  await hooks.get('model_call_started')(bareCompaction, {});
  await hooks.get('model_call_started')({sessionKey: liv, runId: 'liv-session:compaction:cmp-2'}, {sessionId: 'liv-session'});  // session id from ctx
  assert.deepEqual(await f.ledger(), ['liv closed']);
  assert.deepEqual(await f.statuses(), ['✅ Closed']);
});

test('a /compact with no run id on an idle thread does not keep another agent\'s next run from settling', async (t) => {
  const f = await closedThread(t), {hooks} = await f.instance();
  await hooks.get('gateway_start')({}, {getCron: () => ({list: async () => []})});
  await hooks.get('model_call_started')(bareCompaction, {});
  await hooks.get('llm_input')({sessionKey: max, runId: 'm1'}, {});
  await hooks.get('agent_end')({sessionKey: max, runId: 'm1'}, {});
  assert.deepEqual(await f.ledger(), ['max working', 'max act']);
  assert.deepEqual(await f.statuses(), ['🔄 Working', '✋ Act'], 'the root settles when the only real run ends');
});

test('a run that begins by compacting under its own run id is that one run', async (t) => {
  const f = await closedThread(t), {hooks} = await f.instance();
  await hooks.get('gateway_start')({}, {getCron: () => ({list: async () => []})});
  await hooks.get('model_call_started')({sessionKey: max, sessionId: 'max-session', runId: 'm1:compaction:cmp-1'}, {});
  await hooks.get('model_call_started')({sessionKey: max, sessionId: 'max-session', runId: 'm1'}, {});
  await hooks.get('agent_end')({sessionKey: max, sessionId: 'max-session', runId: 'm1'}, {});
  assert.deepEqual(await f.ledger(), ['max working', 'max act']);
  assert.deepEqual(await f.statuses(), ['🔄 Working', '✋ Act']);
});

test('startup returns every interrupted run to the human, except a thread already running again', async (t) => {
  const interrupted = [
    {channel: 'C123', threadId: '1790050400.000001', agent: 'max', sessionKey: params.sessionKey, runId: 'dead'},
    {channel: 'C999', threadId: '1790050500.000001', agent: 'liv', sessionKey: 'agent:liv:slack:channel:c999:thread:1790050500.000001', runId: 'gone'},
  ];
  const f = await statusHost(t, {interruptedRuns: async () => interrupted});
  await f.hooks.get('llm_input')(params, {});
  await f.hooks.get('cron_reconciled')({reason: 'reload'}, {getCron: () => ({list: async () => []})});
  assert.equal(f.ledger.length, 1, 'a scheduler reload settles nothing');
  await f.hooks.get('cron_reconciled')({reason: 'startup'}, {getCron: () => ({list: async () => []})});
  assert.deepEqual(f.ledger.slice(1).map(({channel, status, runId, recovery, agent}) => [channel, status, runId, recovery, agent]), [['C999', 'act', 'gone', true, 'liv']]);
  assert.deepEqual((await f.queued()).map(command => [command.channelId, command.status]), [['C123', '🔄 Working'], ['C999', '✋ Act']]);
});

test('a wake added or removed moves a root among act, scheduled and waiting only through a conditional command', async (t) => {
  const f = await statusHost(t);
  const changed = (action, jobs) => f.cron(jobs).then(() => f.hooks.get('cron_changed')({action, jobId: 'j1', agentId: 'max', job: wake(Date.now() + 60_000)}, {}));
  await changed('added', [wake(Date.now() + 60_000)]);
  await changed('removed', []);
  await changed('finished', []);
  await f.hooks.get('llm_input')(params, {});
  await changed('added', [wake(Date.now() + 60_000)]);
  // No instance needs to know a run is live: the projector drops a conditional command on a working root.
  assert.deepEqual((await f.queued()).map(({status, when}) => [status, when]),
    [['🗓️ Scheduled', ['✋ Act', '🚧 Waiting']], ['✋ Act', ['🗓️ Scheduled', '🚧 Waiting']], ['🔄 Working', undefined], ['🗓️ Scheduled', ['✋ Act', '🚧 Waiting']]]);
  const gated = wake(undefined, {sessionTarget: `session:${params.sessionKey}`, schedule: {kind: 'stream', command: ['tail']}});
  await f.cron([gated]).then(() => f.hooks.get('cron_changed')({action: 'updated', jobId: 'j1', agentId: 'max', job: gated}, {}));
  assert.deepEqual((await f.queued()).at(-1), {...(await f.queued()).at(-1), status: '🚧 Waiting', when: ['✋ Act', '🗓️ Scheduled']});
  assert.equal(wakeRoute({sessionTarget: 'isolated'}), undefined);
  assert.deepEqual(wakeRoute({sessionKey: params.sessionKey}), route);
});

test('interrupted runs are the threads whose newest recent ledger record is still working', async (t) => {
  const dataRoot = await mkdtemp(join(tmpdir(), 'ledger-'));
  t.after(() => rm(dataRoot, {recursive: true, force: true}));
  const events = join(dataRoot, 'evidence/sessions/events');
  await mkdir(events, {recursive: true});
  const record = (thread, lifecycle, runId) => JSON.stringify({kind: 'lifecycle.set', logicalSessionId: `slack:C1:${thread}`, agent: 'liv',
    details: {channelId: 'C1', threadId: thread, lifecycle}, sourceRef: {sessionKey: `agent:liv:slack:channel:c1:thread:${thread}`, runId}});
  await writeFile(join(events, '2026-12-05.jsonl'), `${record('5.000001', 'working', 'too-old')}\n`);
  await writeFile(join(events, '2026-12-08.jsonl'), [record('1.000001', 'working', 'a'), record('2.000001', 'working', 'b'), record('1.000001', 'act', 'a')].join('\n'));
  await writeFile(join(events, '2026-12-09.jsonl'), [record('3.000001', 'working', 'c'), JSON.stringify({kind: 'usage.cost'}), record('3.000001', 'closed'), '{"kind":"lifecycle.set", torn'].join('\n'));
  assert.deepEqual(await interruptedRuns(dataRoot, {now: new Date('2026-12-09T15:00:00Z')}),
    [{channel: 'C1', threadId: '2.000001', agent: 'liv', sessionKey: 'agent:liv:slack:channel:c1:thread:2.000001', runId: 'b'}]);
  const now = new Date('2026-12-09T15:00:00Z');
  assert.equal(await threadClosed(dataRoot, 'C1', '3.000001', {now}), true, 'the close is the newest record');
  assert.equal(await threadClosed(dataRoot, 'C1', '3.000001', {now, admitted: 'c'}), true, 'the run was admitted before that close');
  assert.equal(await threadClosed(dataRoot, 'C1', '3.000001', {now, admitted: 'd'}), false, 'a run the ledger has not seen is new');
  assert.equal(await threadClosed(dataRoot, 'C1', '1.000001', {now}), false);
  assert.equal(await threadClosed(dataRoot, 'C1', '9.000001', {now}), false, 'a thread with no record is not closed');
});
