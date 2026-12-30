import importlib.util
import contextlib
import io
import json
import os
import pathlib
import shutil
import subprocess
import tempfile
import unittest
import unittest.mock
from datetime import datetime, timezone


SCRIPT = pathlib.Path(__file__).parents[1] / "build-session-console.py"
SPEC = importlib.util.spec_from_file_location("session_console", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)
import openclaw_sessions  # noqa: E402  (the builder put ops/lib on sys.path)


class SessionConsoleTest(unittest.TestCase):
    def test_defaults_exclude_gateway_worker_and_account_details(self):
        agents = {"defaults": {"model": "global"}, "entries": {
            "one": {"model": {"primary": "p/main@p:account", "fallbacks": ["p/other"]},
                    "subagents": {"model": "p/worker"}},
            "two": {"model": "p/second"}}}
        self.assertEqual(MODULE.agent_models({"agents": agents}),
                         {"one": ["p/main", "p/other"], "two": ["p/second"]})
        self.assertEqual(MODULE.agent_models({}), {})

    def test_session_bound_never_drops_open_threads(self):
        sessions = [
            {"id": "new-completed", "status": "completed"},
            {"id": "older-open", "status": "needs_you"},
            {"id": "scheduled", "status": "idle", "workflow": {"state": "scheduled"}},
            {"id": "waiting", "status": "idle", "workflow": {"state": "waiting"}},
            {"id": "stale-error", "status": "error"},
            {"id": "old-completed", "status": "completed"},
        ]
        self.assertEqual(
            [item["id"] for item in MODULE.bounded_sessions(sessions, limit=1)],
            ["older-open", "scheduled", "waiting"],
        )

    def test_builds_redacted_append_only_ledger_and_shared_session(self):
        with tempfile.TemporaryDirectory() as root:
            root = pathlib.Path(root)
            data = root / "data"
            agents = root / "agents"
            for agent in ("liv", "max"):
                sessions = agents / agent / "sessions"
                sessions.mkdir(parents=True)
                runtime_id = f"runtime-{agent}"
                transcript = sessions / f"{runtime_id}.jsonl"
                transcript.write_text(json.dumps({"type": "message", "message": {
                    "role": "user", "content": "Fix the gateway with token=super-secret-value"
                }}) + "\n")
                registry = {f"agent:{agent}:slack:channel:c1:thread:123.45": {
                    "sessionId": runtime_id, "sessionFile": str(transcript),
                    "groupId": "C1", "groupChannel": "#ops", "lastThreadId": "123.45",
                    "displayName": "Slack thread #ops: Stable root request",
                    "status": "running" if agent == "liv" else "done", "model": "test-model",
                    "modelProvider": "openai", "updatedAt": 1787300000000,
                }}
                (sessions / "sessions.json").write_text(json.dumps(registry))
                records = [
                    {"type": "session.started", "ts": "2026-08-21T12:00:00Z", "traceId": runtime_id,
                     "seq": 1, "sessionId": runtime_id, "provider": "openai", "modelId": "test-model", "data": {}},
                    {"type": "tool.call", "ts": "2026-08-21T12:00:01Z", "traceId": runtime_id,
                     "seq": 2, "sessionId": runtime_id, "data": {"name": "exec", "arguments": {
                         "command": "curl -H 'Authorization: Bearer abcdefghijklmnop' https://example.test?q=secret"}}},
                    {"type": "tool.result", "ts": "2026-08-21T12:00:02Z", "traceId": runtime_id,
                     "seq": 3, "sessionId": runtime_id, "data": {"name": "exec", "success": True,
                      "output": "ok xoxb-1234567890abcdef sk-proj-1234567890abcdef"}},
                ]
                (sessions / f"{runtime_id}.trajectory.jsonl").write_text(
                    "".join(json.dumps(record) + "\n" for record in records)
                )

            result, additions = MODULE.build(str(data), str(agents))
            self.assertEqual(additions, 6)
            self.assertEqual(result["summary"]["total"], 1)
            self.assertEqual(result["summary"]["active"], 1)
            session = result["sessions"][0]
            self.assertEqual(session["agents"], ["liv", "max"])
            self.assertEqual(session["title"], "#ops · liv, max")
            summary_path = data / "generated" / "sessions" / session["summaryMarkdown"]
            self.assertTrue(summary_path.exists())
            self.assertIn("# Session summary", summary_path.read_text())
            self.assertIn("**Agents:** liv, max", summary_path.read_text())
            self.assertNotIn("Stable root request", json.dumps(result))
            ledger = "".join(path.read_text() for path in (data / "evidence" / "sessions" / "events").glob("*.jsonl"))
            self.assertNotIn("abcdefghijklmnop", ledger)
            self.assertNotIn("xoxb-1234567890abcdef", ledger)
            self.assertNotIn("sk-proj-1234567890abcdef", ledger)

            _, second_additions = MODULE.build(str(data), str(agents))
            self.assertEqual(second_additions, 0)

    def test_status_set_event_classifies_on_human_not_idle(self):
        events = [
            {
                "kind": "status.set",
                "ts": "2026-08-24T15:00:00Z",
                "details": {"threadId": "123.45", "status": "act", "emoji": "raised_hand"},
            }
        ]
        workflow = MODULE.workflow_states(events)["123.45"]
        self.assertEqual(workflow["state"], "needs_you")
        self.assertEqual(workflow["emoji"], "raised_hand")
        self.assertEqual(workflow["outbound"], "act")
        self.assertEqual(
            MODULE.classify({"runStatuses": ["done"], "updatedAt": "2026-08-01T00:00:00Z"}, workflow, datetime.now(timezone.utc)),
            "needs_you",
        )

    def test_waiting_status_set_event_maps_to_the_waiting_state(self):
        events = [{"kind": "status.set", "ts": "2026-08-24T15:00:00Z", "details": {"threadId": "123.45", "status": "waiting"}}]
        workflow = MODULE.workflow_states(events)["123.45"]
        self.assertEqual((workflow["state"], workflow["emoji"], workflow["outbound"]), ("waiting", "construction", "waiting"))

    def test_legacy_reaction_does_not_create_outbound_status(self):
        events = [{
            "kind": "tool.call",
            "ts": "2026-08-24T15:00:00Z",
            "details": {"tool": "message", "arguments": {
                "action": "react", "emoji": "raised_hand", "messageId": "123.45"
            }},
        }]
        self.assertEqual(MODULE.workflow_states(events), {})

    def test_working_expires_when_no_run_is_running(self):
        workflow = {"state": "active", "outbound": "working"}
        self.assertIsNone(MODULE.effective_workflow(workflow, ["done"]))
        self.assertEqual(MODULE.effective_workflow(workflow, ["running"]), workflow)
        act = {"state": "needs_you", "outbound": "act"}
        self.assertEqual(MODULE.effective_workflow(act, ["done"]), act)


ZERO = {'input': 0, 'output': 0, 'cacheRead': 0, 'cacheWrite': 0}
MILLION = dict(ZERO, input=1_000_000)


class SubagentRunCaptureTest(unittest.TestCase):
    ROOT_KEY = 'agent:liv:slack:channel:c1:thread:123.45'
    # Synthetic list prices: one dollar per million input tokens, ten per million output.
    PRICES = {'basis': 'api-list-price-equivalent', 'currency': 'USD', 'unit': 'per-million-tokens', 'models': {'model-a': [
        {'effectiveFrom': '2026-01-01', 'input': 1, 'output': 10, 'cacheRead': 0, 'cacheWrite': 0, 'cacheWrite1h': 2, 'source': 'synthetic'}]}}

    def setUp(self):
        import sqlite3
        from unittest import mock
        patcher = mock.patch.object(MODULE.activity.pricing, 'TABLE', self.PRICES)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = pathlib.Path(self.temp.name)
        self.claude = self.root / 'claude'
        agent_db = self.root / 'agents' / 'liv' / 'agent' / 'openclaw-agent.sqlite'
        agent_db.parent.mkdir(parents=True)
        (self.root / 'state').mkdir()
        self.agent = sqlite3.connect(agent_db)
        self.state = sqlite3.connect(self.root / 'state' / 'openclaw.sqlite')
        self.addCleanup(self.agent.close)
        self.addCleanup(self.state.close)
        self.agent.executescript('''
            CREATE TABLE session_nodes (session_key TEXT PRIMARY KEY, current_session_id TEXT, entry_json TEXT, updated_at INTEGER);
            CREATE TABLE session_windows (
                session_id TEXT PRIMARY KEY, session_key TEXT, created_at INTEGER, updated_at INTEGER,
                started_at INTEGER, ended_at INTEGER, status TEXT, chat_type TEXT, channel TEXT,
                account_id TEXT, model_provider TEXT, model TEXT, agent_harness_id TEXT,
                parent_session_key TEXT, spawned_by TEXT, display_name TEXT);
            CREATE TABLE transcript_events (session_id TEXT, seq INTEGER, event_json TEXT, created_at INTEGER,
                event_zstd BLOB, message_role TEXT, PRIMARY KEY(session_id, seq));
            CREATE TABLE session_transcript_archives (session_id TEXT, generation TEXT, session_key TEXT, reason TEXT,
                encoding TEXT, archive_blob BLOB, archive_name TEXT UNIQUE, created_at INTEGER);
        ''')
        self.state.execute('CREATE TABLE subagent_runs (run_id TEXT PRIMARY KEY, child_session_key TEXT, created_at INTEGER, payload_json TEXT)')
        self.node(self.ROOT_KEY, 'root', {'groupId': 'C1', 'lastThreadId': '123.45', 'status': 'done'})
        # Session counters describe the last call only; they are never a run total.
        self.node('agent:liv:subagent:a', 'child-a', {'lastRunId': 'run-a', 'thinkingLevel': 'high', 'model': 'm', 'modelProvider': 'p',
                                                  'inputTokens': 10, 'outputTokens': 5, 'totalTokens': 15,
                                                  'estimatedCostUsd': 0.25, 'endedAt': 1787300060000, 'status': 'done'})
        self.node('agent:liv:subagent:d', 'child-d', {'lastRunId': 'run-d', 'inputTokens': 3, 'status': 'running'})
        self.add_run('run-a', 'agent:liv:subagent:a', self.ROOT_KEY, ended=('ok', 60000))
        self.add_run('run-b', 'agent:liv:subagent:b', 'agent:liv:subagent:a', ended=('timeout', 30000))  # child session deleted
        self.add_run('run-c', 'agent:liv:subagent:c', self.ROOT_KEY)
        self.add_run('run-d', 'agent:liv:subagent:d', self.ROOT_KEY, ended=('error', 1000))
        # A run of two model calls: a tool-call step without tokens, then the record holding the run's sum.
        self.say('root', 1, 'r0', ZERO, run_id='turn-1')
        self.say('root', 2, 'r0-result', None, role='toolResult')
        self.say('root', 3, 'r1', dict(MILLION, input=2_000_000, contextUsage={'state': 'known', 'promptTokens': 1_000_000, 'totalTokens': 1_000_000}), run_id='turn-1')
        self.say('root', 4, 'r3', None, role='user')
        self.say('child-a', 1, 'a1', MILLION)
        self.say('child-a', 2, 'a2', dict(ZERO, output=100_000))
        self.archive('child-b', 'agent:liv:subagent:b', [self.record('b1', dict(ZERO, input=500_000))])

    def node(self, key, session_id, entry):
        entry = dict(entry, sessionId=session_id, updatedAt=1787300000000)
        self.agent.execute('INSERT OR REPLACE INTO session_nodes VALUES (?, ?, ?, ?)', (key, session_id, json.dumps(entry), entry['updatedAt']))
        self.agent.execute('INSERT OR IGNORE INTO session_windows (session_id, session_key, created_at, updated_at) VALUES (?, ?, ?, ?)',
                           (session_id, key, entry['updatedAt'], entry['updatedAt']))
        self.agent.commit()

    def record(self, record_id, usage, role='assistant', run_id=None, provider='provider', api=None, when=None, model='model-a'):
        message = {'role': role, 'content': 'SYNTHETIC PRIVATE REPLY', 'provider': provider, 'model': model}
        if api:
            message['api'] = api
        if usage is not None:
            message['usage'] = usage
        if run_id:
            message['__openclaw'] = {'runId': run_id}
        return {'type': 'message', 'id': record_id, 'timestamp': when or '2026-08-21T12:00:30.000Z', 'message': message}

    def say(self, session_id, seq, record_id, usage, role='assistant', run_id=None, **record):
        self.agent.execute('INSERT INTO transcript_events VALUES (?, ?, ?, ?, NULL, ?)',
                           (session_id, seq, json.dumps(self.record(record_id, usage, role, run_id, **record)), seq, role))
        self.agent.commit()

    def archive(self, session_id, key, records, compress=False):
        blob = ''.join(json.dumps(record) + '\n' for record in records).encode()
        if compress:
            node = os.environ.get('NODE_BIN') or shutil.which('node')
            blob = subprocess.run([node, '-e', 'process.stdout.write(require("zlib").zstdCompressSync(require("fs").readFileSync(0)))'],
                                  input=blob, capture_output=True, check=True).stdout
        self.agent.execute('INSERT INTO session_transcript_archives VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
                           (session_id, 'g1', key, 'deleted', 'zstd' if compress else 'identity', blob, f'{session_id}.jsonl.deleted', 1))
        self.agent.commit()

    def add_run(self, run_id, child, parent, ended=None):
        payload = {'childSessionKey': child, 'requesterSessionKey': parent, 'requesterAgentId': 'liv',
                   'createdAt': 1787300000000, 'task': 'SYNTHETIC PRIVATE BRIEF', 'taskName': 'synthetic-purpose',
                   'runtime': 'subagent', 'execution': {'status': 'running'}}
        if ended:
            payload['execution'] = {'status': 'terminal', 'startedAt': 1787300000000, 'endedAt': 1787300000000 + ended[1],
                                    'outcome': {'status': ended[0], 'elapsedMs': ended[1]}}
        self.state.execute('INSERT INTO subagent_runs VALUES (?, ?, ?, ?)', (run_id, child, 1787300000000, json.dumps(payload)))
        self.state.commit()

    def build(self):
        return MODULE.build(str(self.root / 'data'), str(self.root / 'agents'), claude_root=str(self.claude))

    def test_a_pass_that_appends_usage_reports_captures_those_session_records_again(self):
        captured = []
        build = lambda: MODULE.build(str(self.root / 'data'), str(self.root / 'agents'), claude_root=str(self.claude), capture=lambda *args: captured.append(args))
        build()
        self.assertEqual(captured, [(str(self.root / 'data'), str(self.root / 'agents'), str(self.claude),
                                     ['agent:liv:subagent:b', 'openclaw:liv:child-a', 'slack:C1:123.45'])], 'once, after the reports are in the ledger')
        build()
        self.assertEqual(len(captured), 1, 'a pass that appends nothing captures nothing')
        runs = []
        fake = lambda argv, **options: runs.append(argv) or subprocess.CompletedProcess(argv, 1, '', 'Traceback\nKeyError: gone\n')
        with contextlib.redirect_stderr(io.StringIO()) as err:
            MODULE.capture_session_records('data', str(self.root / 'agents') + '/', '/claude', ['slack:C1:123.45', 'gone'], run=fake)
        self.assertEqual([argv[1:] for argv in runs], [[str(SCRIPT.parents[1] / 'session-records/session_records.py'), '--data-root', os.path.abspath('data'),
                                                        '--openclaw-state', str(self.root), '--claude-root', '/claude', 'write', '--session', session]
                                                       for session in ('slack:C1:123.45', 'gone')])
        self.assertIn('"error": "KeyError: gone"', err.getvalue(), 'a failed capture is reported and the next still runs')

    def ledger(self):
        return [json.loads(line) for path in sorted((self.root / 'data/evidence/sessions/events').glob('*.jsonl'))
                for line in path.read_text().splitlines()]

    def session(self, result):
        return next(item for item in result['sessions'] if item['id'] == 'slack:C1:123.45')

    def test_runs_and_transcript_usage_are_captured_once_and_priced_by_code(self):
        from jsonschema import Draft202012Validator, FormatChecker
        result, additions = self.build()
        self.assertEqual(additions, 12)  # four spawns, three ended runs, five usage reports (one is the first call's unavailable mark)
        validator = Draft202012Validator(json.loads((SCRIPT.parents[2] / 'schemas/session-event.schema.json').read_text()), format_checker=FormatChecker())
        for row in self.ledger():
            validator.validate(row)
        self.assertNotIn('SYNTHETIC PRIVATE', json.dumps(self.ledger()) + json.dumps(result))
        usage = {row['id']: row for row in self.ledger() if row['kind'] == 'usage.cost'}
        self.assertEqual(sorted(usage), [f'openclaw:usage:liv:{name}' for name in ('child-a:a1', 'child-a:a2', 'child-b:b1', 'root:r1', 'root:run:turn-1')])
        # Evidence holds observed tokens and the model; the amount is computed when read.
        self.assertEqual({row['cost']['status'] for row in usage.values()}, {'unavailable'})
        mark = usage['openclaw:usage:liv:root:run:turn-1']
        self.assertEqual((mark['cost']['tokens'], mark['cost']['model'], mark['runId']), ({}, 'provider/model-a', 'turn-1'))
        root_call = usage['openclaw:usage:liv:root:r1']
        self.assertEqual((root_call['logicalSessionId'], root_call['runId'], root_call['cost']['model'], root_call['cost']['tokens']['input']),
                         ('slack:C1:123.45', 'turn-1', 'provider/model-a', 2_000_000))
        self.assertEqual(usage['openclaw:usage:liv:child-b:b1']['logicalSessionId'], 'agent:liv:subagent:b')
        completed = {row['runId']: row for row in self.ledger() if row['kind'] == 'run.completed'}
        self.assertEqual({(row['cost']['status'], json.dumps(row['cost']['tokens'])) for row in completed.values()}, {('unavailable', '{}')})
        self.assertEqual((completed['run-a']['outcome'], completed['run-d']['outcome']), ('succeeded', 'failed'))
        self.assertEqual((completed['run-a']['run']['purpose'], completed['run-a']['run']['harness']), ('synthetic-purpose', 'subagent'))
        self.assertEqual((completed['run-b']['run']['parentSessionId'], completed['run-b']['run']['rootSessionId']), ('openclaw:liv:child-a', 'slack:C1:123.45'))

        session = self.session(result)
        self.assertEqual(session['workerRuns'], 4)
        self.assertEqual([run['runId'] for run in session['runs']], ['run-a', 'run-c', 'run-d'])
        worker = session['runs'][0]
        self.assertEqual((worker['purpose'], worker['harness'], worker['model'], worker['reasoning'], worker['durationMs']),
                         ('synthetic-purpose', 'subagent', 'p/m', 'high', 60000))
        self.assertEqual((worker['tokens']['total'], worker['cost']), (1_100_000, {'amount': 2.0, 'reports': 2, 'unavailable': 0}))
        self.assertEqual([(run['runId'], run['cost']['amount']) for run in worker['children']], [('run-b', 0.5)])  # from the archive
        self.assertEqual([run['cost']['amount'] for run in session['runs'][1:]], [None, None])
        cost = session['cost']
        self.assertEqual((cost['basis'], cost['amount'], cost['root']['amount'], cost['workers']['amount']), ('api-list-price-equivalent', 4.5, 2.0, 2.5))
        self.assertEqual((cost['reports'], cost['unavailable']), (5, 1))  # run-d ended with no observable usage
        self.assertEqual([(row['runId'], row['amount']) for row in cost['byRun']], [('turn-1', 2.0)])
        self.assertEqual(sum(group['estimated'] for group in session['spend']), 4.5)
        self.assertNotIn('eventIds', session['spend'][0])
        summary = (self.root / 'data/generated/sessions' / session['summaryMarkdown']).read_text()
        self.assertIn('**Worker runs:** 4', summary)
        self.assertIn('**Cost:** $4.50 API list-price equivalent (root $2.00, workers $2.50); 1 of 5 usage reports unpriced', summary)
        self.assertEqual(self.build()[1], 0)
        # An unknown part of the total is named, never shown as zero.
        workers_only = dict(cost, root=dict(cost['root'], amount=None))
        self.assertIn('(root unavailable, workers $2.50)', MODULE.cost_text(workers_only))
        self.assertEqual(MODULE.cost_text(dict(cost, amount=None)), 'Unavailable')
        self.assertEqual(MODULE.cost_text(None), 'Unavailable')

    def test_only_a_whole_run_count_is_reported_with_tokens(self):
        context = lambda prompt: {'state': 'known', 'promptTokens': prompt, 'totalTokens': prompt}
        seq = iter(range(100, 1000))
        def run(run_id, *steps, **record):
            """Each step is a usage dict for an assistant record; a tool result separates the steps."""
            for index, usage in enumerate(steps):
                if index:
                    self.say('root', next(seq), f'{run_id}-t{index}', None, role='toolResult')
                self.say('root', next(seq), f'{run_id}-{index}', usage, run_id=run_id, **record)
        run('single', MILLION)  # one call, nothing before it: its count is the run
        run('sum', ZERO, dict(MILLION, contextUsage=context(500_000)))  # prompt larger than the last call's context: a sum
        run('last', ZERO, dict(MILLION, contextUsage=context(1_000_000)))  # equal: the last of several calls
        run('blind', ZERO, MILLION)  # several calls and no context figure
        run('empty', ZERO, ZERO)  # steps only: no count at all
        run('cli', MILLION, provider='claude-cli', api='cli')
        self.say('root', next(seq), 'mirror', MILLION, run_id='mirrored', provider='openclaw')
        self.say('root', next(seq), 'old-a', MILLION)  # no run id: per-call and complete
        self.say('root', next(seq), 'old-b', ZERO)  # no run id and no count
        self.say('root', next(seq), 'old-c', ZERO)  # another: the session's one mark covers both
        result, _ = self.build()
        usage = {row['id'].split(':', 4)[4]: row for row in self.ledger() if row['id'].startswith('openclaw:usage:liv:root:')}
        reported = lambda name: json.dumps(usage[name]['cost']['tokens'], sort_keys=True)
        for name in ('single-0', 'sum-1', 'old-a'):
            self.assertEqual(usage[name]['cost']['tokens']['input'], 1_000_000, name)
        for name in ('run:last', 'run:blind', 'run:empty', 'run:sum', 'cli-0', 'uncounted'):
            self.assertEqual((name, reported(name)), (name, '{}'))
        self.assertFalse([name for name in usage if 'mirror' in name or name == 'run:single' or name in ('old-b', 'old-c')])
        self.assertEqual((usage['uncounted']['runId'], usage['uncounted']['cost']['model']), (None, 'provider/model-a'))
        self.assertEqual(usage['run:last']['runId'], 'last')
        self.assertEqual(usage['cli-0']['cost']['model'], 'claude-cli/model-a')
        self.assertNotIn('SYNTHETIC PRIVATE', json.dumps(self.ledger()))
        # Runs without a whole count stay visible as unavailable beside the priced ones.
        cost = self.session(result)['cost']
        by_run = {row['runId']: row for row in cost['byRun']}
        self.assertEqual({name: (by_run[name]['amount'], by_run[name]['unavailable']) for name in ('single', 'sum', 'last', 'blind', 'empty', 'cli')},
                         {'single': (1.0, 0), 'sum': (1.0, 0), 'last': (None, 1), 'blind': (None, 1), 'empty': (None, 1), 'cli': (None, 1)})
        self.assertEqual((cost['amount'], cost['root']['unavailable'], cost['unavailable']), (7.5, 5, 6))
        self.assertEqual(self.build()[1], 0)

    def test_a_run_counted_in_a_later_build_is_priced_once(self):
        self.say('root', 20, 'p0', ZERO, run_id='turn-p')
        self.say('root', 21, 'p0-result', None, role='toolResult')
        first = next(row for row in self.session(self.build()[0])['cost']['byRun'] if row['runId'] == 'turn-p')
        self.assertEqual((first['amount'], first['reports'], first['unavailable']), (None, 1, 1))
        # The record at the cursor is a tool result: context for the next record, not read again.
        self.say('root', 22, 'p1', dict(MILLION, contextUsage={'state': 'known', 'promptTokens': 1_000_000, 'totalTokens': 1_000_000}), run_id='turn-p')
        result, additions = self.build()
        self.assertEqual(additions, 0)  # one call of several: the run's mark already stands
        self.say('root', 23, 'p2', None, role='toolResult')
        self.say('root', 24, 'p3', dict(MILLION, input=3_000_000, contextUsage={'state': 'known', 'promptTokens': 1_000_000, 'totalTokens': 1_000_000}), run_id='turn-p')
        result, additions = self.build()
        self.assertEqual(additions, 1)
        later = next(row for row in self.session(result)['cost']['byRun'] if row['runId'] == 'turn-p')
        self.assertEqual((later['amount'], later['reports'], later['unavailable']), (3.0, 1, 0))
        self.assertEqual(self.build()[1], 0)

    def test_the_cursor_row_is_context_and_is_not_read_again(self):
        cursors, archives = {}, []
        read = lambda: [(record['id'], after_tool) for sid, _, record, after_tool in MODULE.iter_assistant_records(self.root, 'liv', cursors, archives) if sid == 'root']
        self.assertEqual(read(), [('r0', False), ('r1', True)])
        self.assertEqual(read(), [])
        self.say('root', 20, 'x0', None, role='toolResult')
        self.say('root', 21, 'x1', MILLION, run_id='turn-x')
        self.say('root', 22, 'x2', MILLION, run_id='turn-x')
        self.assertEqual(read(), [('x1', True), ('x2', False)])

    def test_archived_transcript_gives_the_same_events_as_the_live_one(self):
        for seq, (record_id, usage, role) in enumerate((('s0', ZERO, 'assistant'), ('s1', None, 'toolResult'), ('s2', MILLION, 'assistant'),
                                                          ('s3', None, 'user'), ('s4', MILLION, 'assistant')), 30):
            self.say('scenario', seq, record_id, usage, role=role, run_id='turn-s' if record_id in ('s0', 's2') else None)
        self.node('agent:liv:subagent:s', 'scenario', {'status': 'done'})
        events = lambda: sorted((json.dumps(row, sort_keys=True) for row in MODULE.usage_events(
            self.root, {'cursors': {}, 'archives': {}}, lambda agent, session_id, key: f'openclaw:{agent}:{session_id}') if 'scenario' in row['id']))
        live = events()
        self.assertEqual(len(live), 2)  # the run's mark (a tool result precedes its only count, with no context figure) and one old-style record
        rows = [json.loads(row[0]) for row in self.agent.execute("SELECT event_json FROM transcript_events WHERE session_id = 'scenario' ORDER BY seq")]
        self.agent.execute("DELETE FROM transcript_events WHERE session_id = 'scenario'")
        self.archive('scenario', 'agent:liv:subagent:s', rows)
        self.assertEqual(events(), live)

    def test_plugin_started_root_thread_is_not_a_worker_run(self):
        thread = 'agent:liv:slack:channel:c1:thread:678.90'
        self.node(thread, 'thread', {'lastRunId': 'run-t', 'endedAt': 1787300060000, 'status': 'done'})
        self.add_run('run-t', thread, 'agent:liv:main', ended=('ok', 60000))
        self.add_run('run-e', 'agent:liv:subagent:e', thread, ended=('ok', 1000))
        entries, logical = {}, {}
        MODULE.registry_index(str(self.root / 'agents'), {}, entries, logical)
        rows = MODULE.run_events(list(MODULE.iter_subagent_runs(self.root)), entries, logical)
        self.assertNotIn('run-t', {row['runId'] for row in rows})
        spawned = next(row for row in rows if row['id'] == 'openclaw:run.spawned:run-e')
        self.assertEqual(spawned['run']['rootSessionId'], spawned['run']['parentSessionId'])
        self.assertTrue(MODULE.is_worker_session('agent:liv:dashboard:x', {'spawnDepth': 1, 'spawnedBy': thread}))
        self.assertFalse(MODULE.is_worker_session(thread, {}))

    def test_usage_survives_child_cleanup_state_loss_and_resumes_after_new_calls(self):
        before = self.session(self.build()[0])['cost']
        # The host deletes the finished child and archives its transcript.
        records = [json.loads(row[0]) for row in self.agent.execute("SELECT event_json FROM transcript_events WHERE session_id = 'child-a' ORDER BY seq")]
        for table, column in (('transcript_events', 'session_id'), ('session_windows', 'session_id'), ('session_nodes', 'current_session_id')):
            self.agent.execute(f'DELETE FROM {table} WHERE {column} = ?', ('child-a',))
        self.archive('child-a', 'agent:liv:subagent:a', records, compress=True)
        result, additions = self.build()
        self.assertEqual((additions, self.session(result)['cost']), (0, before))
        os.unlink(self.root / 'data/generated/sessions/state.json')
        self.assertEqual(self.build()[1], 0)
        self.say('root', 10, 'r4', MILLION, run_id='turn-2')
        result, additions = self.build()
        self.assertEqual((additions, self.session(result)['cost']['root']['amount']), (1, 3.0))
        self.assertEqual(self.build()[1], 0)

    def test_a_run_first_seen_after_cleanup_still_gets_its_archived_usage(self):
        self.add_run('run-e', 'agent:liv:subagent:e', self.ROOT_KEY, ended=('ok', 5))
        self.archive('child-e', 'agent:liv:subagent:e', [self.record('e1', dict(ZERO, input=3_000_000))])
        late = next(run for run in self.session(self.build()[0])['runs'] if run['runId'] == 'run-e')
        self.assertEqual((late['sessionId'], late['cost']['amount']), ('agent:liv:subagent:e', 3.0))

    # A CLI turn is priced from the CLI's own call log; its session is bound to one CLI session id.
    CLI = 'agent:liv:slack:channel:c2:thread:9.9'

    def cli_session(self, session_id='cli', binding='cli-1', key=None):
        entry = {'groupId': 'C2', 'lastThreadId': '9.9', 'status': 'done'}
        if binding:
            entry['cliSessionBindings'] = {'claude-cli': {'sessionId': binding}}
        self.node(key or self.CLI, session_id, entry)

    def turn(self, seq, record_id, when, session_id='cli', **record):
        """The host's CLI turn record: one call's tokens, which are never the source of a CLI turn's price."""
        self.say(session_id, seq, record_id, MILLION, provider='claude-cli', api='cli', when=when, **record)

    def call(self, message_id, when, model='model-a', cache=None, **counts):
        usage = {'input_tokens': 0, 'output_tokens': 0, 'cache_read_input_tokens': 0, 'cache_creation_input_tokens': 0,
                 'cache_creation': {'ephemeral_5m_input_tokens': 0, 'ephemeral_1h_input_tokens': 0}}
        for key, value in counts.items():
            usage[key] = value
        if cache:
            usage['cache_creation'] = {'ephemeral_5m_input_tokens': cache[0], 'ephemeral_1h_input_tokens': cache[1]}
            usage['cache_creation_input_tokens'] = sum(cache)
        return {'type': 'assistant', 'timestamp': when, 'message': {'id': message_id, 'model': model, 'usage': usage,
                                                                    'content': [{'type': 'text', 'text': 'SYNTHETIC PRIVATE CALL TEXT'}]}}

    def write_log(self, cli_id, lines, subagent=None):
        main = self.claude / 'projects' / 'project-dir' / f'{cli_id}.jsonl'
        main.parent.mkdir(parents=True, exist_ok=True)
        main.write_text(''.join(json.dumps(line) + '\n' for line in lines) + 'not json\n')
        if subagent:
            (main.parent / cli_id / 'subagents').mkdir(parents=True, exist_ok=True)
            (main.parent / cli_id / 'subagents' / 'agent-1.jsonl').write_text(''.join(json.dumps(line) + '\n' for line in subagent))

    def cli_usage(self, session_id='cli'):
        return {row['id'].split(f':{session_id}:', 1)[1]: row for row in self.ledger() if row['kind'] == 'usage.cost' and f':{session_id}:' in row['id']}

    def amounts(self, result, logical='slack:C2:9.9'):
        return {row['runId']: row['amount'] for row in next(item for item in result['sessions'] if item['id'] == logical)['cost']['byRun']}

    def test_a_cli_turn_is_priced_from_the_summed_calls_of_its_window(self):
        self.cli_session()
        self.turn(1, 't1', '2026-08-21T12:00:10.300Z')
        self.turn(2, 't2', '2026-08-21T12:01:30.300Z')
        self.write_log('cli-1', [
            self.call('m1', '2026-08-21T12:00:06Z', input_tokens=1, output_tokens=1),  # streaming: only the last line of a call counts
            self.call('m1', '2026-08-21T12:00:08Z', input_tokens=1_000_000, output_tokens=100_000, cache_read_input_tokens=5, cache=(100_000, 200_000)),
            self.call('syn', '2026-08-21T12:00:09Z', model='<synthetic>', input_tokens=999_999_999),
            self.call('m3', '2026-08-21T12:01:20Z', input_tokens=2_000_000),
            self.call('m4', '2026-08-21T12:02:00Z', input_tokens=7_000_000),  # after the second turn: a later turn's call
        ], subagent=[self.call('m2', '2026-08-21T12:00:09Z', input_tokens=1_000_000)])
        result, additions = self.build()
        usage = self.cli_usage()
        self.assertEqual(sorted(usage), ['t1', 't2'])  # the mark's event ids
        self.assertEqual(usage['t1']['cost']['tokens'], {'input': 2_000_000, 'output': 100_000, 'cacheRead': 5, 'cacheWrite': 100_000, 'cacheWrite1h': 200_000})
        self.assertEqual(usage['t2']['cost']['tokens']['input'], 2_000_000)
        self.assertEqual((usage['t1']['cost']['model'], usage['t1']['cost']['usageId']), ('claude-cli/model-a', 'openclaw:usage:liv:cli:t1'))
        self.assertNotIn('SYNTHETIC PRIVATE', json.dumps(self.ledger()) + json.dumps(result))
        # $1 and $10 per million input and output; 1h cache writes at $2: 2 + 1 + 0.4, and 2.
        self.assertEqual(self.amounts(result), {None: 5.4})
        cost = next(item for item in result['sessions'] if item['id'] == 'slack:C2:9.9')['cost']
        self.assertEqual((cost['amount'], cost['unavailable'], cost['reports']), (5.4, 0, 2))
        self.assertEqual(cost['byModel'][0]['tokens']['cacheWrite1h'], 200_000)
        self.assertEqual(cost['byModel'][0]['tokens']['total'], 4_400_005)
        self.assertEqual(self.build()[1], 0)

    def test_a_later_turn_takes_its_window_from_the_cached_bound_or_from_a_full_reread(self):
        self.cli_session()
        self.turn(1, 't1', '2026-08-21T12:00:10.300Z')
        calls = [self.call('m1', '2026-08-21T12:00:08Z', input_tokens=1_000_000), self.call('m2', '2026-08-21T12:01:20Z', input_tokens=2_000_000)]
        self.write_log('cli-1', calls)
        self.build()
        self.turn(2, 't2', '2026-08-21T12:01:30.300Z')
        self.assertEqual(self.build()[1], 1)
        self.assertEqual(self.cli_usage()['t2']['cost']['tokens']['input'], 2_000_000)  # not the first turn's call too
        self.assertEqual(self.build()[1], 0)
        # Without the cache the whole transcript is read again, in order, and adds nothing.
        os.unlink(self.root / 'data/generated/sessions/state.json')
        self.assertEqual(self.build()[1], 0)
        self.turn(3, 't3', '2026-08-21T12:02:10.300Z')
        self.write_log('cli-1', calls + [self.call('m3', '2026-08-21T12:02:00Z', input_tokens=3_000_000)])
        os.unlink(self.root / 'data/generated/sessions/state.json')
        self.assertEqual(self.build()[1], 1)
        self.assertEqual({name: row['cost']['tokens']['input'] for name, row in self.cli_usage().items()}, {'t1': 1_000_000, 't2': 2_000_000, 't3': 3_000_000})

    def test_a_cache_from_before_call_logs_never_gives_a_turn_an_open_window(self):
        self.cli_session()
        self.turn(1, 't1', '2026-08-21T12:00:10.300Z')
        self.write_log('cli-1', [self.call('m1', '2026-08-21T12:00:08Z', input_tokens=1_000_000)])
        self.build()
        state = self.root / 'data/generated/sessions/state.json'
        saved = json.loads(state.read_text())
        del saved['usage']['lastCli']
        state.write_text(json.dumps(saved))
        self.write_log('cli-1', [self.call('m1', '2026-08-21T12:00:08Z', input_tokens=1_000_000), self.call('m2', '2026-08-21T12:01:20Z', input_tokens=2_000_000),
                                 self.call('m3', '2026-08-21T12:02:20Z', input_tokens=3_000_000)])
        self.turn(2, 't2', '2026-08-21T12:01:30.300Z')
        self.turn(3, 't3', '2026-08-21T12:02:30.300Z')
        self.build()
        usage = self.cli_usage()
        self.assertEqual(usage['t2']['cost']['tokens'], {})  # where the earlier turn ended is unknown, so nothing is guessed
        self.assertEqual(usage['t3']['cost']['tokens']['input'], 3_000_000)

    def test_a_cli_turn_the_log_does_not_cover_is_the_unavailable_mark(self):
        window = [self.call('m1', '2026-08-21T12:00:08Z', input_tokens=1_000_000)]
        cases = {
            'no binding': (None, window),
            'no log': ('gone', None),
            'no call in the window': ('cli-1', [self.call('late', '2026-08-21T12:30:00Z', input_tokens=1_000_000)]),
            'unusable call': ('cli-1', window + [self.call('bad', '2026-08-21T12:00:09Z', input_tokens=5, cache_creation_input_tokens=9)]),
            'negative count': ('cli-1', window + [self.call('neg', '2026-08-21T12:00:09Z', output_tokens=-1)]),
        }
        for index, (name, (binding, lines)) in enumerate(cases.items()):
            self.cli_session(session_id=f'cli{index}', binding=binding, key=f'agent:liv:slack:channel:c3:thread:{index}.1')
            self.turn(1, 't1', '2026-08-21T12:00:10.300Z', session_id=f'cli{index}')
            if lines is not None:
                self.write_log(binding, lines)
            self.build()
            mark = self.cli_usage(f'cli{index}')['t1']
            self.assertEqual((name, mark['cost']['tokens'], mark['cost']['model'], mark['cost']['usageId']),
                             (name, {}, 'claude-cli/model-a', f'openclaw:usage:liv:cli{index}:t1'))
            self.assertEqual(self.cli_usage(f'cli{index}').keys(), {'t1'})
        # Another CLI provider is never read from this log.
        self.cli_session(session_id='other', binding='cli-1', key='agent:liv:slack:channel:c4:thread:1.1')
        self.say('other', 1, 'o1', MILLION, provider='codex-cli', api='cli', when='2026-08-21T12:00:10.300Z')
        self.build()
        self.assertEqual(self.cli_usage('other')['o1']['cost']['tokens'], {})

    def test_a_second_model_in_the_window_gets_its_own_report(self):
        self.cli_session()
        self.turn(1, 't1', '2026-08-21T12:00:10.300Z')
        self.turn(2, 't2', '2026-08-21T12:01:10.300Z', model='model-b')
        self.write_log('cli-1', [
            self.call('m1', '2026-08-21T12:00:06Z', input_tokens=1_000_000),
            self.call('m2', '2026-08-21T12:00:08Z', model='model-b', input_tokens=2_000_000),
            self.call('m3', '2026-08-21T12:01:08Z', model='model-a', input_tokens=3_000_000)])
        self.build()
        usage = self.cli_usage()
        self.assertEqual(sorted(usage), ['t1', 't1:model-b', 't2', 't2:model-a'])
        self.assertEqual((usage['t1']['cost']['model'], usage['t1']['cost']['tokens']['input']), ('claude-cli/model-a', 1_000_000))
        self.assertEqual((usage['t1:model-b']['cost']['model'], usage['t1:model-b']['cost']['tokens']['input'], usage['t1:model-b']['cost']['usageId']),
                         ('claude-cli/model-b', 2_000_000, 'openclaw:usage:liv:cli:t1:model-b'))
        # The turn's own model made no call in the window: its report stays the mark.
        self.assertEqual((usage['t2']['cost']['model'], usage['t2']['cost']['tokens']), ('claude-cli/model-b', {}))
        self.assertEqual((usage['t2:model-a']['cost']['model'], usage['t2:model-a']['cost']['tokens']['input']), ('claude-cli/model-a', 3_000_000))
        self.assertEqual(self.build()[1], 0)

    def test_an_archived_copy_or_a_lost_log_of_a_priced_turn_adds_nothing(self):
        self.cli_session()
        self.turn(1, 't1', '2026-08-21T12:00:10.300Z')
        self.write_log('cli-1', [self.call('m1', '2026-08-21T12:00:08Z', input_tokens=1_000_000)])
        before = self.build()[0]
        self.assertEqual(self.amounts(before), {None: 1.0})
        # The log passes its retention and state is lost: the live record is read again without calls.
        shutil.rmtree(self.claude)
        os.unlink(self.root / 'data/generated/sessions/state.json')
        result, additions = self.build()
        self.assertEqual((additions, self.amounts(result)), (0, {None: 1.0}))
        # The host deletes the session; its archived transcript has no binding.
        records = [json.loads(row[0]) for row in self.agent.execute("SELECT event_json FROM transcript_events WHERE session_id = 'cli' ORDER BY seq")]
        for table, column in (('transcript_events', 'session_id'), ('session_windows', 'session_id'), ('session_nodes', 'current_session_id')):
            self.agent.execute(f'DELETE FROM {table} WHERE {column} = ?', ('cli',))
        self.archive('cli', self.CLI, records)
        os.unlink(self.root / 'data/generated/sessions/state.json')
        self.assertEqual(self.build()[1], 0)
        self.assertEqual(sorted(self.cli_usage()), ['t1'])

    def test_run_less_records_without_counts_share_one_mark_per_session(self):
        self.node('agent:liv:subagent:old', 'old', {'status': 'done'})
        for seq, when in enumerate(('2026-08-21T12:00:01Z', '2026-08-21T12:00:02Z', '2026-08-21T12:00:03Z'), 1):
            self.say('old', seq, f'o{seq}', ZERO, when=when)
        self.say('old', 4, 'o4', MILLION, when='2026-08-21T12:00:04Z')  # a counted record keeps its own report
        self.build()
        usage = self.cli_usage('old')
        self.assertEqual(sorted(usage), ['o4', 'uncounted'])
        self.assertEqual((usage['uncounted']['ts'], usage['uncounted']['runId'], usage['uncounted']['cost']['tokens']), ('2026-08-21T12:00:01Z', None, {}))
        self.assertEqual(self.build()[1], 0)


class ClaudeCallReaderTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = pathlib.Path(self.temp.name)

    def lines(self, *rows, subagents=()):
        main = self.root / 'projects' / 'some-dir' / 'cli-1.jsonl'
        main.parent.mkdir(parents=True, exist_ok=True)
        main.write_text('\n'.join(row if isinstance(row, str) else json.dumps(row) for row in rows) + '\n')
        for index, rows_ in enumerate(subagents):
            (main.parent / 'cli-1' / 'subagents').mkdir(parents=True, exist_ok=True)
            (main.parent / 'cli-1' / 'subagents' / f'a{index}.jsonl').write_text('\n'.join(json.dumps(row) for row in rows_) + '\n')

    def call(self, ident='m1', usage=None, **message):
        usage = {'input_tokens': 1, 'output_tokens': 2, 'cache_read_input_tokens': 3, 'cache_creation_input_tokens': 7,
                 'cache_creation': {'ephemeral_5m_input_tokens': 4, 'ephemeral_1h_input_tokens': 3}} if usage is None else usage
        return {'type': 'assistant', 'timestamp': '2026-08-21T12:00:00Z', 'message': dict({'id': ident, 'model': 'model-a', 'usage': usage}, **message)}

    def test_calls_are_the_last_line_per_id_across_files_and_never_carry_content(self):
        self.lines('', self.call('m1', usage={'input_tokens': 9}), self.call('m1'), {'type': 'user', 'message': {'content': 'SYNTHETIC PRIVATE'}},
                   self.call('s', model='<synthetic>'), self.call('m2', content='SYNTHETIC PRIVATE'), subagents=[[self.call('m3')]])
        calls = MODULE.read_calls(self.root, 'cli-1')
        self.assertEqual(len(calls), 3)
        self.assertEqual(calls[0][1:], ('model-a', {'input': 1, 'output': 2, 'cacheRead': 3, 'cacheWrite': 4, 'cacheWrite1h': 3}))
        self.assertNotIn('SYNTHETIC PRIVATE', repr(calls))
        self.assertEqual(calls[0][0].isoformat(), '2026-08-21T12:00:00+00:00')

    def test_a_call_with_unusable_counts_is_reported_unusable(self):
        good = self.call()['message']['usage']
        broken = [dict(good, input_tokens=-1), dict(good, output_tokens=True), dict(good, cache_read_input_tokens=1.5), dict(good, cache_creation_input_tokens=8),
                  {key: value for key, value in good.items() if key != 'cache_creation'}, dict(good, cache_creation={'ephemeral_5m_input_tokens': 7}),
                  {key: value for key, value in good.items() if key != 'input_tokens'}, 'text']
        self.lines(*[self.call(f'b{index}', usage=usage) for index, usage in enumerate(broken)], self.call('ok'))
        calls = MODULE.read_calls(self.root, 'cli-1')
        self.assertEqual([tokens is None for _, _, tokens in calls], [True] * len(broken) + [False])

    def test_no_log_no_calls(self):
        self.assertEqual(MODULE.read_calls(self.root, 'cli-1'), [])
        self.assertEqual(MODULE.read_calls(self.root / 'absent', 'cli-1'), [])
        self.assertEqual(MODULE.read_calls(None, 'cli-1'), [])
        self.lines(self.call())
        for ident in ('../cli-1', '', None, 'a/b'):
            self.assertEqual(MODULE.read_calls(self.root, ident), [])


class CanonicalSessionReaderTest(unittest.TestCase):
    def setUp(self):
        import sqlite3
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = pathlib.Path(self.temp.name)
        self.path = self.root / 'agents' / 'liv' / 'agent' / 'openclaw-agent.sqlite'
        self.path.parent.mkdir(parents=True)
        self.db = sqlite3.connect(self.path)
        self.addCleanup(self.db.close)
        self.db.executescript('''
            CREATE TABLE session_nodes (session_key TEXT PRIMARY KEY, current_session_id TEXT, entry_json TEXT, updated_at INTEGER);
            CREATE TABLE session_windows (
                session_id TEXT PRIMARY KEY, session_key TEXT, created_at INTEGER, updated_at INTEGER,
                started_at INTEGER, ended_at INTEGER, status TEXT, chat_type TEXT, channel TEXT,
                account_id TEXT, model_provider TEXT, model TEXT, agent_harness_id TEXT,
                parent_session_key TEXT, spawned_by TEXT, display_name TEXT);
            CREATE TABLE transcript_events (session_id TEXT, seq INTEGER, event_json TEXT, created_at INTEGER, PRIMARY KEY(session_id, seq));
        ''')
        self.key = 'agent:liv:slack:channel:c1:thread:123.45'
        self.entry = {'sessionId': 'current', 'updatedAt': 2000, 'status': 'done',
                      'inputTokens': 13, 'outputTokens': 5, 'estimatedCostUsd': 0.02,
                      'archivedAt': 2500, 'groupId': 'C1', 'lastThreadId': '123.45',
                      'origin': {'provider': 'slack', 'label': '#ops'}, 'model': 'current-model'}
        self.db.execute('INSERT INTO session_nodes VALUES (?, ?, ?, ?)', (self.key, 'current', json.dumps(self.entry), 2000))
        for sid, status, updated in [('current', 'done', 2000), ('historical', 'done', 1000)]:
            self.db.execute('INSERT INTO session_windows (session_id,session_key,created_at,updated_at,status,model,model_provider) VALUES (?,?,?,?,?,?,?)', (sid, self.key, updated-500, updated, status, sid+'-model', 'openai'))
        self.db.commit()

    def test_current_and_archived_windows_preserve_identity_without_duplicate_usage(self):
        entries = list(MODULE.iter_sessions(self.root, 'liv', include_history=True))
        self.assertEqual([entry['sessionId'] for _, entry in entries], ['current', 'historical'])
        self.assertEqual([key for key, _ in entries], [self.key, self.key])
        current, history = [entry for _, entry in entries]
        self.assertEqual(current['inputTokens'], 13)
        self.assertEqual(current['archivedAt'], 2500)
        self.assertEqual(history['status'], 'done')
        self.assertEqual(history['updatedAt'], 1000)
        self.assertEqual(history['model'], 'historical-model')
        self.assertEqual(history['groupId'], 'C1')
        self.assertNotIn('inputTokens', history)
        self.assertTrue(history['sessionFile'].startswith('sqlite:liv:historical:'))
        self.assertEqual(len(list(MODULE.iter_sessions(self.root, 'liv'))), 1)

    def test_canonical_window_and_session_key_restore_slack_projection_fields(self):
        self.entry.pop('lastThreadId')
        self.entry.pop('status')
        self.entry['groupId'] = 'c1'
        self.db.execute(
            'UPDATE session_nodes SET entry_json = ? WHERE session_key = ?',
            (json.dumps(self.entry), self.key),
        )
        self.db.execute(
            "UPDATE session_windows SET status = 'running', channel = 'slack', chat_type = 'channel' WHERE session_id = 'current'",
        )
        self.db.commit()

        key, current = next(iter(MODULE.iter_sessions(self.root, 'liv')))
        self.assertEqual(key, self.key)
        self.assertEqual(current['groupId'], 'c1')
        self.assertEqual(current['lastThreadId'], '123.45')
        self.assertEqual(current['lastChannel'], 'slack')
        self.assertEqual(current['channel'], 'slack')
        self.assertEqual(current['chatType'], 'channel')
        self.assertEqual(current['status'], 'running')

        result, _ = MODULE.build(str(self.root/'data'), str(self.root/'agents'), dry_run=True)
        projected = result['sessions'][0]
        self.assertEqual(projected['channelId'], 'C1')
        self.assertEqual(projected['threadId'], '123.45')
        self.assertEqual(projected['status'], 'active')

    def test_zstd_transcript_payloads_decode_in_seq_order(self):
        records = [{'type': 'message', 'message': {'role': 'user', 'content': 'small'}},
                   {'type': 'message', 'message': {'role': 'assistant', 'content': 'x' * 2048}}]
        node = os.environ.get('NODE_BIN') or shutil.which('node')
        blob = subprocess.run([node, '-e', 'process.stdout.write(require("zlib").zstdCompressSync(require("fs").readFileSync(0)))'],
                              input=json.dumps(records[1]).encode(), capture_output=True, check=True).stdout
        self.db.execute('ALTER TABLE transcript_events ADD COLUMN event_zstd BLOB')
        self.db.execute('INSERT INTO transcript_events VALUES (?, ?, NULL, ?, ?)', ('current', 2, 2, blob))
        self.db.execute('INSERT INTO transcript_events VALUES (?, ?, ?, ?, NULL)', ('current', 1, json.dumps(records[0]), 1))
        self.db.commit()
        self.assertEqual(list(MODULE.iter_transcript_records(self.root, 'liv', self.entry)), records)

    def brotli(self, text):
        node = os.environ.get('NODE_BIN') or shutil.which('node')
        return subprocess.run([node, '-e', 'process.stdout.write(require("zlib").brotliCompressSync(require("fs").readFileSync(0)))'],
                              input=text.encode(), capture_output=True, check=True).stdout

    def trajectory_table(self, rows):
        """OpenClaw 2026.12 layout: events of 1 KiB or more are brotli in event_payload and event_json is empty."""
        self.db.execute('CREATE TABLE trajectory_runtime_events (session_id TEXT NOT NULL, seq INTEGER NOT NULL, run_id TEXT, '
                        'event_json TEXT NOT NULL, created_at INTEGER NOT NULL, event_utf8_bytes INTEGER, event_payload BLOB, event_codec TEXT, '
                        'PRIMARY KEY (session_id, seq))')
        for seq, event in rows:
            text = json.dumps(event)
            packed = len(text) >= 1024
            self.db.execute('INSERT INTO trajectory_runtime_events VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
                            ('current', seq, 'run-1', '' if packed else text, 1000 + seq, len(text.encode()),
                             self.brotli(text) if packed else None, 'br' if packed else None))
        self.db.commit()

    def test_brotli_trajectory_events_are_read_with_the_plain_ones(self):
        small = {'type': 'prompt.submitted', 'data': {}}
        large = {'type': 'model.completed', 'data': {'text': 'x' * 2048}}
        self.trajectory_table([(1, small), (2, large), (3, small)])
        events = list(MODULE.iter_trajectory_events(self.root, 'liv'))
        self.assertEqual([row['event'] for row in events], [small, large, small])
        self.assertEqual([row['seq'] for row in events], [1, 2, 3])

    def test_trajectory_payload_that_cannot_be_trusted_stops_the_read(self):
        self.trajectory_table([(1, {'type': 'model.completed', 'data': {'text': 'x' * 2048}})])
        self.db.execute('UPDATE trajectory_runtime_events SET event_utf8_bytes = event_utf8_bytes - 1')
        self.db.commit()
        with self.assertRaises(openclaw_sessions.SessionStoreError):
            list(MODULE.iter_trajectory_events(self.root, 'liv'))
        self.db.execute('UPDATE trajectory_runtime_events SET event_codec = ?', ('lz4',))
        self.db.commit()
        with self.assertRaisesRegex(openclaw_sessions.SessionStoreError, 'codec'):
            list(MODULE.iter_trajectory_events(self.root, 'liv'))

    def test_build_completes_with_brotli_trajectory_events(self):
        self.trajectory_table([(1, {'type': 'session.started', 'ts': '2026-09-09T12:00:00Z', 'data': {}}),
                               (2, {'type': 'model.completed', 'ts': '2026-09-09T12:00:01Z', 'data': {'text': 'x' * 2048}})])
        result, _ = MODULE.build(str(self.root/'data'), str(self.root/'agents'), dry_run=True)
        self.assertEqual(result['summary']['total'], 1)

    def test_transcript_event_shape_order_usage_and_wal_visibility(self):
        self.db.execute('PRAGMA journal_mode=WAL')
        records = [
            {'type': 'message', 'timestamp': '2026-09-09T12:00:00Z', 'message': {'role': 'user', 'content': 'A synthetic title'}},
            {'type': 'message', 'timestamp': '2026-09-09T12:00:01Z', 'message': {'role': 'assistant', 'usage': {'input': 7, 'output': 3}, 'content': []}},
        ]
        for seq in (2, 1):
            self.db.execute('INSERT INTO transcript_events VALUES (?, ?, ?, ?)', ('current', seq, json.dumps(records[seq-1]), seq))
        self.db.commit()
        before = self.path.read_bytes()
        self.assertEqual(list(MODULE.iter_transcript_records(self.root, 'liv', self.entry)), records)
        self.assertEqual(self.path.read_bytes(), before)
        result, additions = MODULE.build(str(self.root/'data'), str(self.root/'agents'), dry_run=True)
        self.assertEqual(additions, 0)
        self.assertEqual(result['summary']['total'], 1)
        self.assertNotIn('A synthetic title', json.dumps(result))
        self.assertEqual(result['sessions'][0]['inputTokens'], 13)
        self.assertEqual(result['sessions'][0]['status'], 'completed')
        self.assertFalse((self.root/'data').exists())

    def test_db_error_never_falls_back_to_stale_registry_or_transcript(self):
        import sqlite3
        sessions = self.root/'agents'/'liv'/'sessions'
        sessions.mkdir()
        (sessions/'sessions.json').write_text(json.dumps({'stale': {'sessionId': 'stale'}}))
        self.db.execute('DROP TABLE session_nodes')
        self.db.commit()
        with self.assertRaises(sqlite3.DatabaseError):
            list(MODULE.iter_sessions(self.root, 'liv'))
        self.db.execute('DROP TABLE transcript_events')
        self.db.commit()
        with self.assertRaises(sqlite3.DatabaseError):
            list(MODULE.iter_transcript_records(self.root, 'liv', self.entry))

    def test_invalid_canonical_json_fails_closed(self):
        self.db.execute("UPDATE session_nodes SET entry_json = '{broken'")
        self.db.commit()
        with self.assertRaises(ValueError):
            list(MODULE.iter_sessions(self.root, 'liv'))

    def test_canonical_identity_mismatch_fails_closed(self):
        self.db.execute("UPDATE session_nodes SET current_session_id = 'other'")
        self.db.commit()
        with self.assertRaises(ValueError):
            list(MODULE.iter_sessions(self.root, 'liv'))

    def test_transcript_only_node_retains_history(self):
        self.db.execute("UPDATE session_nodes SET entry_json = '{}'")
        self.db.commit()
        self.assertEqual(list(MODULE.iter_sessions(self.root, 'liv')), [])
        self.assertEqual({entry['sessionId'] for _, entry in MODULE.iter_sessions(self.root, 'liv', include_history=True)}, {'current', 'historical'})

    def test_legacy_fallback_when_canonical_database_absent(self):
        legacy = self.root/'agents'/'max'/'sessions'
        legacy.mkdir(parents=True)
        entry = {'sessionId': 'legacy', 'sessionFile': 'legacy.jsonl', 'inputTokens': 4}
        (legacy/'sessions.json').write_text(json.dumps({'legacy-key': entry}))
        record = {'type': 'message', 'message': {'role': 'user', 'content': 'legacy'}}
        (legacy/'legacy.jsonl').write_text('incomplete json\n'+json.dumps(record)+'\n')
        self.assertEqual(list(MODULE.iter_sessions(self.root, 'max')), [('legacy-key', entry)])
        self.assertEqual(list(MODULE.iter_transcript_records(self.root, 'max', entry)), [record])
        self.assertEqual(list(MODULE.iter_agent_ids(self.root)), ['liv', 'max'])
        self.assertFalse((self.root/'agents'/'max'/'agent').exists())


    def test_unopenable_canonical_database_is_skipped_not_fatal(self):
        shut = self.root/'agents'/'max'/'agent'/'openclaw-agent.sqlite'
        shut.parent.mkdir(parents=True)
        shut.write_bytes(b'')
        shut.chmod(0)
        self.addCleanup(shut.chmod, 0o600)
        with contextlib.redirect_stderr(io.StringIO()) as stderr:
            self.assertEqual(list(MODULE.iter_sessions(self.root, 'max')), [])
        self.assertIn('skipping', stderr.getvalue())

    def test_known_71_auth_schema_allows_legacy_but_partial_canonical_does_not(self):
        import sqlite3
        old = self.root/'agents'/'max'/'agent'/'openclaw-agent.sqlite'
        old.parent.mkdir(parents=True)
        sessions = old.parent.parent/'sessions'
        sessions.mkdir()
        entry = {'sessionId': 'legacy', 'sessionFile': 'legacy.jsonl'}
        (sessions/'sessions.json').write_text(json.dumps({'legacy': entry}))
        record = {'type': 'message', 'message': {'role': 'user', 'content': 'legacy'}}
        (sessions/'legacy.jsonl').write_text(json.dumps(record)+'\n')
        db = sqlite3.connect(old)
        self.addCleanup(db.close)
        db.executescript("""
            PRAGMA user_version=1;
            CREATE TABLE schema_meta(meta_key TEXT, role TEXT, schema_version INTEGER, agent_id TEXT);
            INSERT INTO schema_meta VALUES ('primary', 'agent', 1, 'max');
        """)
        for table in ('cache_entries', 'auth_profile_store', 'auth_profile_state', 'memory_index_meta', 'memory_index_sources', 'memory_index_chunks', 'memory_embedding_cache', 'memory_index_state'):
            db.execute(f'CREATE TABLE {table}(synthetic TEXT)')
        db.commit()
        self.assertEqual(list(MODULE.iter_sessions(self.root, 'max')), [('legacy', entry)])
        self.assertEqual(list(MODULE.iter_transcript_records(self.root, 'max', entry)), [record])
        db.execute('CREATE VIRTUAL TABLE memory_index_chunks_fts USING fts5(text)')
        db.execute('CREATE TABLE memory_index_chunks_vec(synthetic TEXT)')
        db.execute('CREATE TABLE memory_index_chunks_vec_chunks(synthetic TEXT)')
        db.commit()
        self.assertEqual(list(MODULE.iter_sessions(self.root, 'max')), [('legacy', entry)])
        db.execute('CREATE TABLE session_windows(session_id TEXT)')
        db.commit()
        with self.assertRaises(sqlite3.DatabaseError):
            list(MODULE.iter_sessions(self.root, 'max'))


class BuildOnChangeTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = pathlib.Path(temp.name)
        self.data, self.agents = self.root / "data", self.root / "agents"
        sessions = self.agents / "liv" / "sessions"
        sessions.mkdir(parents=True)
        (sessions / "sessions.json").write_text(json.dumps({"agent:liv:slack:channel:c1:thread:123.45": {
            "sessionId": "r1", "groupId": "C1", "lastThreadId": "123.45", "status": "done", "updatedAt": 1787300000000}}))
        self.trajectory = sessions / "r1.trajectory.jsonl"
        self.trajectory.write_text(json.dumps({"type": "session.started", "ts": "2026-08-21T12:00:00Z", "seq": 1, "sessionId": "r1", "data": {}}) + "\n")

    def build(self):
        return MODULE.build(str(self.data), str(self.agents))

    def test_a_pass_that_finds_nothing_new_is_skipped_and_unchanged_records_are_kept(self):
        first, _ = self.build()
        self.build()  # the first pass's own appends are new input once
        current = self.data / "generated" / "sessions" / "current.json"
        before = current.read_bytes()
        self.assertEqual(self.build(), (None, 0))
        self.assertEqual(current.read_bytes(), before)
        record = self.data / "generated" / "sessions" / first["sessions"][0]["record"]
        os.utime(record, ns=(1, 1))
        day = next((self.data / "evidence" / "sessions" / "events").glob("*.jsonl"))
        other = dict(json.loads(day.read_text().splitlines()[0]), id="other:1", logicalSessionId="slack:C9:9.9", traceId="other")
        with open(day, "a") as handle:
            handle.write(json.dumps(other) + "\n")
        result, _ = self.build()
        self.assertEqual(len(result["sessions"]), 2)
        self.assertEqual(record.stat().st_mtime_ns, 1, "another session's change leaves this record alone")
        with open(self.trajectory, "a") as handle:
            handle.write(json.dumps({"type": "tool.call", "ts": "2026-08-21T12:05:00Z", "seq": 2, "sessionId": "r1", "data": {"name": "exec"}}) + "\n")
        self.build()
        self.assertNotEqual(record.stat().st_mtime_ns, 1)

    def test_generated_at_is_when_the_inputs_were_read(self):
        before = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
        result, _ = self.build()
        self.assertLessEqual(before, result["generatedAt"])
        self.assertLessEqual(result["generatedAt"], MODULE.utc_now())

    def test_a_change_during_a_pass_earns_exactly_one_more_pass(self):
        marker = self.data / MODULE.CHANGE_MARKER
        passes = []

        def build(*args):
            passes.append(args)
            if len(passes) == 1:
                marker.parent.mkdir(parents=True, exist_ok=True)
                marker.write_text("run ended\n")
            return None, 0

        argv = ["build-session-console.py", "--data-root", str(self.data), "--openclaw-root", str(self.agents)]
        with unittest.mock.patch.object(MODULE, "build", build), unittest.mock.patch("sys.argv", argv), contextlib.redirect_stdout(io.StringIO()) as out:
            MODULE.main()
        self.assertEqual(len(passes), 2)
        self.assertEqual([json.loads(line)["skipped"] for line in out.getvalue().splitlines()], [True, True])


if __name__ == "__main__":
    unittest.main()
