import copy
from datetime import datetime, timezone
import importlib.util
import json
from pathlib import Path
import plistlib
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

    def test_cli_dispatches_to_observer(self):
        with tempfile.TemporaryDirectory() as root:
            result = subprocess.run([once.sys.executable, '-B', once.__file__, 'verify',
                                     str(Path(root) / self.label)], text=True, capture_output=True)
        self.assertEqual(result.returncode, 2)
        self.assertIn('Deploy check will retry: FileNotFoundError', result.stderr)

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


class DeployCheckTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.directory = self.root / 'generated/reports/deploy-jobs' / (once.PREFIX + 'b' * 32)
        self.directory.mkdir(parents=True)
        self.current = self.root / 'current'
        self.current.mkdir()
        self.report = self.root / 'operations/deploy-transactions/openclaw-build/activation'
        self.report.mkdir(parents=True)
        self.request = dict(data=temp.name, runtime=temp.name, agent='one', approval='approve', channel='C1',
                            revisions=dict(frameworkRevision='a', instanceRevision='b'),
                            accounts=['one', 'two'], changes=['Meals by voice', 'Fix the footer'])
        once.save(self.current / 'manifest.json', dict(buildId='build', **self.request['revisions']))
        once.save(self.directory / 'request.json', self.request)
        once.save(self.report / 'restart-approval.json', dict(approvalId='approve'))
        self.before = dict(pid=123, started='Monday', uptimeMs=200)
        self.after = dict(self.before, uptimeMs=300)
        self.logs()
        self.status = dict(service=dict(loaded=True, runtime=dict(pid=123)), rpc=dict(ok=True))
        self.rows = [dict(accountId=name, connected=True, running=True) for name in self.request['accounts']]
        self.config = dict(configRevisionHash='new', appliedConfigHash='new')

        def gateway(*args):
            return {'--require-rpc': self.status, 'channels.status': dict(channelAccounts=dict(slack=self.rows)),
                    'config.get': self.config}[args[-1]]

        self.gateway = self.patch('gateway', side_effect=gateway)
        self.adapter = once.post
        self.post = self.patch('post', side_effect=['1000000000.000001', '1000000000.000002'])
        patch = mock.patch.object(once.subprocess, 'run', return_value=subprocess.CompletedProcess(
            [], 0, 'state = not running\nlast exit code = 0\n', ''))
        self.addCleanup(patch.stop)
        self.run_command = patch.start()

    def patch(self, target, **kwargs):
        patch = mock.patch.object(once, target, **kwargs)
        self.addCleanup(patch.stop)
        return patch.start()

    def logs(self, path='switch', plugins='untouched'):
        gateway = 'restarted' if path == 'restart' else 'same'
        line = f'Deploy complete: path={path} gateway={gateway} (reason). Report: {self.report}\n'
        (self.directory / 'stdout.log').write_text(line)
        (self.directory / 'stderr.log').touch()
        once.save(self.report / 'result.json', dict(path=path, gateway=gateway, plugins=plugins,
                                                    gatewayBefore=self.before, gatewayAfter=self.after))

    def check(self, expected_exit=0):
        with mock.patch.object(once.sys, 'argv', [once.__file__, 'verify', str(self.directory)]):
            self.assertEqual(once.main(), expected_exit)
        return once.read(self.directory / 'verdict.json')

    def test_handoff_arms_only_observer_to_repeat_and_cleans_up_on_failure(self):
        manifest = dict(agents=['one'], paths=dict(dataRoot=str(self.root), runtimeRoot=str(self.root)),
                        channels=['slack.json'])
        once.save(self.root / 'humanware.instance.json', manifest)
        slack = dict(enabled=True, adapter='slack', accounts={'one': {}, 'two': {}, 'off': {'enabled': False}})
        approval = self.root / 'approval.json'
        args = SimpleNamespace(instance=self.root, framework=once.DEPLOY.parent.parent, openclaw_version=None,
                               agent='one', channel='C1')
        self.patch('write_approval', return_value=approval)
        self.patch('merged_changes', return_value=[])
        for channel in ('C1', 'C2'):
            approval.touch()
            if channel == 'C2':
                slack['registry'] = {'ops': {'channelId': channel}}
            once.save(self.root / 'slack.json', slack)
            self.run_command.side_effect = [subprocess.CompletedProcess([], 0, 'revision\n', '')] * 3 + [
                OSError('handoff failed'), None]
            with self.assertRaises(OSError):
                once.launch(args)
            observer, job, cleanup = [c.args[0] for c in self.run_command.call_args_list[-3:]]
            directory = Path(observer[-1]).parent
            spec = plistlib.loads(Path(observer[-1]).read_bytes())
            self.assertEqual(spec['ProgramArguments'][-2:], ['verify', str(directory)])
            self.assertEqual(spec['StartInterval'], 60)
            self.assertNotIn('StartInterval', plistlib.loads(Path(job[-1]).read_bytes()))
            self.assertEqual(cleanup, [once.CTL, 'bootout', f"{once.DOMAIN}/{spec['Label']}"])
            self.assertFalse(approval.exists())
            request = once.read(directory / 'request.json')
            self.assertEqual(request['accounts'], ['one', 'two'])
            self.assertEqual(request['channel'], channel)

    def test_lost_job_is_not_mistaken_for_success_or_relaunched(self):
        self.run_command.return_value.returncode = 113
        for _ in range(2):
            self.assertFalse(self.check()['final'])
        verdict = self.check()
        self.assertTrue(verdict['final'])
        self.assertEqual(verdict['state'], 'failed')
        self.assertEqual([call.args[0][2] for call in self.run_command.call_args_list if call.args[0][1] == 'bootout'],
                         [f'{once.DOMAIN}/{self.directory.name}.verify'])

    def test_expired_pending_window_reports_action_not_success(self):
        self.logs('reload', 'pending')
        self.config['appliedConfigHash'] = 'old'
        once.save(self.directory / 'verdict.json', dict(attempts=29, final=False))
        verdict = self.check()
        self.assertTrue(verdict['final'])
        self.assertEqual(verdict['state'], 'pending')
        self.assertEqual(once.read(self.directory / 'delivery.json')['status'], 'act')

    def test_running_job_is_never_unloaded(self):
        self.run_command.return_value.stdout = 'state = running\nlast exit code = 0'
        once.verify(self.directory)
        self.assertEqual(self.run_command.call_count, 1)
        self.post.assert_not_called()

    def test_switch_and_restart(self):
        self.assertEqual(self.check()['state'], 'success')
        self.assertIn('Meals by voice', self.post.call_args_list[0].args[1])
        self.assertIn('Fix the footer', self.post.call_args.args[1])
        self.assertEqual(once.read(self.directory / 'delivery.json')['status'], 'closed')
        self.assertEqual([c.args[0][1] for c in self.run_command.call_args_list[-2:]], ['bootout', 'bootout'])
        self.logs('restart')
        once.save(self.report / 'gateway-status.json', self.status)
        self.assertEqual(once.inspect_deploy(self.directory, self.request, 0)['state'], 'success')

    def test_failed_exit_even_with_completion_line(self):
        self.run_command.return_value.stdout = 'state = not running\nlast exit code = 77'
        self.assertEqual(self.check()['state'], 'failed')
        self.assertEqual(once.read(self.directory / 'delivery.json')['status'], 'act')

    def test_account_outage_is_not_a_failed_deploy_or_missing_job(self):
        self.rows[1]['connected'] = False
        for _ in range(3):
            verdict = self.check()
        self.assertEqual(verdict['disconnected'], ['two'])
        self.assertIn('deploy check failed', self.post.call_args_list[0].args[1])
        self.assertEqual([c.args[0][1] for c in self.run_command.call_args_list[-2:]], ['bootout', 'bootout'])

    def test_false_success_is_rejected(self):
        def failed():
            self.assertEqual(once.inspect_deploy(self.directory, self.request, 0)['state'], 'failed')

        (self.directory / 'stdout.log').write_text('')
        failed()
        for field, value in [('pid', 124), ('started', 'Tuesday'), ('uptimeMs', 100)]:
            self.after[field] = value
            self.logs()
            failed()
            self.after = dict(self.before)
        self.logs()
        self.status['rpc']['ok'] = False
        failed()
        self.status['rpc']['ok'] = True
        self.rows[1]['connected'] = False
        failed()
        self.rows.pop()
        failed()
        self.rows.append(dict(accountId='two', connected=True, running=True))
        self.request['revisions']['instanceRevision'] = 'wrong'
        failed()

    def test_pending_waits_for_applied_hash(self):
        self.logs('reload', 'pending')
        self.config['appliedConfigHash'] = 'old'
        self.assertEqual(self.check()['state'], 'pending')
        self.post.assert_not_called()
        self.config['appliedConfigHash'] = 'new'
        self.assertEqual(self.check()['state'], 'success')

    def test_status_retry_does_not_repost(self):
        self.run_command.side_effect = [self.run_command.return_value, OSError('queue unavailable')]
        self.check(expected_exit=2)
        self.run_command.side_effect = None
        self.check()
        self.assertEqual(self.post.call_count, 2)
        self.assertEqual(once.read(self.directory / 'delivery.json')['status'], 'closed')

    def test_adapter_uses_stable_ids_and_rejects_unconfirmed_delivery(self):
        config = self.current / 'config/openclaw/openclaw.json'
        config.parent.mkdir(parents=True)
        ref = dict(source='exec', provider='test', id='test/BOT')
        provider = dict(env=dict(HUMANWARE_DOPPLER_ENV_FILE='/fake'))
        once.save(config, dict(channels=dict(slack=dict(accounts=dict(one=dict(botToken=ref)))),
                               secrets=dict(providers=dict(test=provider))))
        self.run_command.return_value.stdout = '{"channel":"C2","ts":"1000000000.000001"}'
        with self.assertRaises(ValueError):
            self.adapter(self.request, 'Title')
        self.run_command.return_value.stdout = '{"channel":"C1","ts":"1000000000.000001"}'
        root = self.adapter(self.request, 'Title')
        self.adapter(self.request, 'Body', root)
        attempts = [json.loads(call.args[0][-1]) for call in self.run_command.call_args_list]
        self.assertEqual(attempts[0], attempts[1])
        self.assertNotEqual(attempts[1]['client_msg_id'], attempts[2]['client_msg_id'])
        self.assertEqual(attempts[2]['thread_ts'], root)

    def test_gateway_outage_is_reported_after_bounded_health_rechecks(self):
        self.gateway.side_effect = OSError('offline')
        for _ in range(2):
            self.assertFalse(self.check()['final'])
        verdict = self.check()
        self.assertEqual(verdict['state'], 'failed')
        self.assertTrue(verdict['final'])
        self.assertIn('Gateway health', self.post.call_args.args[1])

    def test_outage_retries_only_unconfirmed_delivery_after_saved_verdict(self):
        self.post.side_effect = ['1000000000.000001', OSError('offline'), '1000000000.000002']
        self.check(expected_exit=2)
        self.assertTrue(once.read(self.directory / 'verdict.json')['final'])
        self.gateway.reset_mock()
        self.run_command.reset_mock()
        self.check()
        self.gateway.assert_not_called()
        self.assertEqual(self.post.call_args_list[1], self.post.call_args_list[2])
        self.assertEqual(self.post.call_count, 3)
        self.assertNotIn('bootstrap', [c.args[0][1] for c in self.run_command.call_args_list])


if __name__ == '__main__':
    unittest.main()
