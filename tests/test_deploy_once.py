import copy
from datetime import datetime, timezone
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
from types import SimpleNamespace
from unittest import mock
import unittest

module = importlib.util.spec_from_file_location('deploy_once', Path(__file__).resolve().parent.parent / 'scripts' / 'deploy-once.py')
once = importlib.util.module_from_spec(module)
module.loader.exec_module(once)


class SupervisorTests(unittest.TestCase):
    def setUp(self):
        self.label = once.PREFIX + 'a' * 32
        self.path = Path('/reports/job.plist')
        self.deploy = Path('/framework/scripts/openclaw-deploy.sh')
        self.spec = once.job_spec(self.label, self.deploy, '/framework', '/instance', '/approval', self.path.parent)
        self.output = f'gui/501/{self.label} = {{\n path = {self.path}\n pid = 123\n}}'

    def verify(self, spec=None, output=None, label=None):
        once.verify_supervisor(label or self.label, 123, output or self.output,
                               self.spec if spec is None else spec, self.path, self.deploy)

    def test_independent_one_shot(self):
        self.verify()

    def test_wrong_pid_or_plist(self):
        for output in (self.output.replace('123', '456'), self.output.replace('/reports/', '/elsewhere/')):
            with self.subTest(output=output), self.assertRaises(ValueError):
                self.verify(output=output)

    def test_repeating_or_substituted_job_rejected(self):
        changes = [('KeepAlive', True), ('KeepAlive', {'SuccessfulExit': False}),
                   ('StartInterval', 10), ('StartCalendarInterval', {'Minute': 0}),
                   ('WatchPaths', ['/tmp']), ('RunAtLoad', False),
                   ('Program', '/bin/sh'), ('Label', 'different')]
        for key, value in changes:
            spec = copy.deepcopy(self.spec)
            spec[key] = value
            with self.subTest(key=key, value=value), self.assertRaises(ValueError):
                self.verify(spec=spec)

    def test_foreign_supervisor(self):
        with self.assertRaises(ValueError):
            self.verify(label='com.apple.Terminal')

    def test_changed_entrypoint(self):
        spec = copy.deepcopy(self.spec)
        spec['ProgramArguments'][0] = '/another/deploy.sh'
        with self.assertRaises(ValueError):
            self.verify(spec=spec)

    def test_pinned_version_argument(self):
        spec = once.job_spec(self.label, self.deploy, '/framework', '/instance', '/approval', self.path.parent, '2026.11.2')
        self.assertEqual(spec['ProgramArguments'][-2:], ['--openclaw-version', '2026.11.2'])
        self.verify(spec=spec)
        spec['ProgramArguments'][6] = '--staged-package'
        with self.assertRaises(ValueError):
            self.verify(spec=spec)

    def test_missing_approval_argument(self):
        spec = copy.deepcopy(self.spec)
        spec['ProgramArguments'] = spec['ProgramArguments'][:4]
        with self.assertRaises(ValueError):
            self.verify(spec=spec)


class ApprovalTests(unittest.TestCase):
    def test_record_is_scoped_and_expires_in_thirty_minutes(self):
        now = datetime(2026, 10, 2, 12, 0, tzinfo=timezone.utc)
        record = once.approval_record('example-os', 'Operator', 'deploy', 'https://pr', 'session', 'thread', False, now)
        # A restart is never implied: the record allows one only when the launch asked for it.
        self.assertIs(record['allowRestart'], False)
        self.assertIs(once.approval_record('example-os', 'Operator', 'deploy', 'https://pr', 'session', 'thread', False, now,
                                           allow_restart=True)['allowRestart'], True)
        self.assertEqual((record['action'], record['decision'], record['instanceId']), ('gateway-restart', 'approve', 'example-os'))
        self.assertEqual((record['approvedAt'], record['expiresAt']), ('2026-10-02T12:00:00Z', '2026-10-02T12:30:00Z'))
        self.assertIs(record['allowActiveSessions'], False)
        self.assertRegex(record['approvalId'], r'^[A-Za-z0-9._-]+$')

    def test_wake_posts_to_the_report_channel(self):
        args = SimpleNamespace(agent='agent-a', channel='C1', thread='1.2')
        completed = subprocess.CompletedProcess([], 0, '{"job":{"id":"wake-1"}}', '')
        with mock.patch.object(once.subprocess, 'run', return_value=completed) as run:
            self.assertEqual(once.schedule_wake(args, 'approval-1', '/reports/job', 'C-OPS', None, 'node status.mjs /data'), 'wake-1')
        command = run.call_args.args[0]
        self.assertEqual(command[command.index('--agent') + 1], 'agent-a')
        self.assertEqual(command[command.index('--to') + 1], 'channel:C-OPS')
        self.assertNotIn('--thread-id', command, 'a Slack ts is not a Telegram topic id')
        self.assertIn('--delete-after-run', command)

    def test_topic_id_stays_with_the_initiating_channel(self):
        args = SimpleNamespace(agent='agent-a', channel='C1', thread='42')
        completed = subprocess.CompletedProcess([], 0, '{"job":{"id":"wake-1"}}', '')
        with mock.patch.object(once.subprocess, 'run', return_value=completed) as run:
            once.schedule_wake(args, 'approval-1', '/reports/job', 'C1', None, 'node status.mjs /data')
            once.schedule_wake(args, 'approval-1', '/reports/job', 'C-OPS', None, 'node status.mjs /data')
        same, other = (call.args[0] for call in run.call_args_list)
        self.assertEqual(same[same.index('--thread-id') + 1], '42')
        self.assertNotIn('--thread-id', other)

    def test_check_tells_the_owner_what_changed_not_the_deploy_internals(self):
        args = SimpleNamespace(agent='agent-a', channel='C1', thread='1.2')
        completed = subprocess.CompletedProcess([], 0, '{"job":{"id":"wake-1"}}', '')

        def prompt(changes):
            with mock.patch.object(once.subprocess, 'run', return_value=completed) as run:
                once.schedule_wake(args, 'approval-1', '/reports/job', 'C-OPS', changes, 'node status.mjs /data')
            command = run.call_args.args[0]
            return command[command.index('--message') + 1]

        named = prompt(['Meals: log by voice (#1)', 'Fix the footer (#2)'])
        self.assertIn('"Meals: log by voice (#1)"; "Fix the footer (#2)"', named)
        self.assertIn('"Humanware deploy: " then what changed for the owner in six words at most', named)
        self.assertIn('"Humanware deploy failed: "', named)
        self.assertIn('plain language', named)
        self.assertIn('leave out IDs', named)
        self.assertIn('run `node status.mjs /data C-OPS <root ts> closed agent-a` when the owner has nothing to do', named)
        self.assertIn('could not be read', prompt(None))
        self.assertIn('no merged changes', prompt([]))

    def test_merged_changes_are_the_commits_since_the_active_runtime(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)

            def git(checkout, *command):
                return subprocess.run(['git', '-C', str(checkout), '-c', 'user.name=t', '-c', 'user.email=t@example.com',
                                       *command], capture_output=True, text=True, check=True).stdout.strip()

            active = {}
            for name, key in (('framework', 'frameworkRevision'), ('instance', 'instanceRevision')):
                (root / name).mkdir()
                git(root / name, 'init', '-q')
                git(root / name, 'commit', '-q', '--allow-empty', '-m', f'{name} live')
                active[key] = git(root / name, 'rev-parse', 'HEAD')
                git(root / name, 'commit', '-q', '--allow-empty', '-m', f'{name} new')
            manifest = {'paths': {'runtimeRoot': str(root / 'runtime')}}
            self.assertIsNone(once.merged_changes(root / 'framework', root / 'instance', manifest),
                              'a first deploy has no active runtime')
            (root / 'runtime/current').mkdir(parents=True)
            (root / 'runtime/current/manifest.json').write_text(json.dumps(active))
            self.assertEqual(once.merged_changes(root / 'framework', root / 'instance', manifest),
                             ['framework new', 'instance new'])

    def test_report_channel_is_the_registered_ops_channel_or_the_initiating_one(self):
        with tempfile.TemporaryDirectory() as directory:
            manifest = {'channels': ['channels/other.json', 'channels/slack.json']}
            channels = Path(directory) / 'channels'
            channels.mkdir()
            (channels / 'other.json').write_text(json.dumps({'adapter': 'other', 'registry': {'ops': {'channelId': 'X'}}}))
            (channels / 'slack.json').write_text(json.dumps({'adapter': 'slack', 'registry': {'ops': {'channelId': 'C-OPS'}}}))
            self.assertEqual(once.report_channel(directory, manifest, 'C1'), 'C-OPS')
            (channels / 'slack.json').write_text(json.dumps({'adapter': 'slack', 'registry': {}}))
            self.assertEqual(once.report_channel(directory, manifest, 'C1'), 'C1')
            self.assertEqual(once.report_channel(directory, {}, 'C1'), 'C1')

    def test_launch_removes_approval_and_wake_when_handoff_fails(self):
        with tempfile.TemporaryDirectory() as directory:
            args = SimpleNamespace(framework='/framework', instance=directory, agent='agent-a', channel='C1',
                                   openclaw_version=None)
            (Path(directory) / 'humanware.instance.json').write_text(json.dumps(
                {'id': 'example-os', 'agents': ['agent-a'], 'paths': {'dataRoot': directory, 'runtimeRoot': directory}}))
            approval = Path(directory) / 'approval.json'
            approval.write_text('{}')
            with mock.patch.object(once, 'write_approval', return_value=approval), \
                    mock.patch.object(once, 'schedule_wake', return_value='wake-1'), \
                    mock.patch.object(once, 'cancel_wake') as cancel, \
                    mock.patch.object(once, 'submit', side_effect=OSError('bootstrap failed')):
                with self.assertRaises(OSError):
                    once.launch(args)
            self.assertFalse(approval.exists())
            cancel.assert_called_once_with('wake-1')

    def test_launch_rejects_agent_outside_instance_manifest(self):
        with tempfile.TemporaryDirectory() as directory:
            args = SimpleNamespace(framework='/framework', instance=directory, agent='stranger', openclaw_version=None)
            (Path(directory) / 'humanware.instance.json').write_text(json.dumps(
                {'id': 'example-os', 'agents': ['agent-a'], 'paths': {'dataRoot': directory}}))
            with mock.patch.object(once, 'write_approval') as write:
                with self.assertRaises(ValueError):
                    once.launch(args)
            write.assert_not_called()

    def test_submit_requires_the_framework_that_owns_the_launcher(self):
        with tempfile.TemporaryDirectory() as directory:
            approval = Path(directory) / 'approval.json'
            approval.write_text('{}')
            with self.assertRaises(ValueError):
                once.submit(directory, directory, approval)


if __name__ == '__main__':
    unittest.main()
