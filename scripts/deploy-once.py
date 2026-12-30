#!/usr/bin/env python3
"""Hand an approved deploy to an independent launchd job that restarts the gateway only when it must.

Instance values come from the instance's humanware.instance.json (`id`,
`paths.dataRoot`, `paths.runtimeRoot`, `agents`, and the Slack declaration's `registry.ops`, where the
check reports); the launchd domain is the invoking user's; the initiating Slack
channel and thread are arguments.
"""
import argparse
from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import uuid

PREFIX = 'com.humanwareos.deploy.'
OPENCLAW = os.environ.get('OPENCLAW_BIN') or shutil.which('openclaw') or '/opt/homebrew/bin/openclaw'
DEPLOY = Path(__file__).resolve().with_name('openclaw-deploy.sh')


def load_manifest(instance):
    return json.loads((Path(instance) / 'humanware.instance.json').read_text())


def job_spec(label, deploy, framework, instance, approval, directory, version=None):
    version_arguments = ['--openclaw-version', version] if version else []
    return {
        'Label': label,
        'ProgramArguments': [str(deploy), '--apply', str(framework), str(instance),
                             '--approval-file', str(approval), *version_arguments],
        'RunAtLoad': True,
        'KeepAlive': False,
        'ProcessType': 'Background',
        'StandardOutPath': str(directory / 'stdout.log'),
        'StandardErrorPath': str(directory / 'stderr.log'),
    }


def verify_supervisor(label, pid, output, spec, plist_path, deploy):
    if not re.fullmatch(re.escape(PREFIX) + r'[0-9a-f]{32}', label):
        raise ValueError('not a managed one-shot deploy')
    fields = dict(re.findall(r'^\s*(path|pid) = (.*?)\s*$', output, re.M))
    if fields.get('pid') != str(pid) or fields.get('path') != str(plist_path):
        raise ValueError('launchd does not own this deployment PID and plist')
    arguments = spec.get('ProgramArguments', [])
    if (len(arguments) not in (6, 8) or arguments[0] != str(deploy) or arguments[1] != '--apply'
            or arguments[4] != '--approval-file' or arguments[6:7] not in ([], ['--openclaw-version'])):
        raise ValueError('unexpected deployment command')
    version = arguments[7] if len(arguments) == 8 else None
    expected = job_spec(label, deploy, arguments[2], arguments[3], arguments[5], plist_path.parent, version)
    if spec != expected or spec.get('KeepAlive') is not False or spec.get('RunAtLoad') is not True:
        raise ValueError('deploy job must run once without timers or keepalive')


def check(pid, label):
    if not label:
        return
    if not re.fullmatch(re.escape(PREFIX) + r'[0-9a-f]{32}', label):
        raise ValueError('unrecognized supervisor; launchctl submit creates an inferred keepalive service. Use deploy-once.py launch')
    result = subprocess.run(['/bin/launchctl', 'print', f'gui/{os.getuid()}/{label}'],
                            capture_output=True, text=True, check=True)
    paths = re.findall(r'^\s*path = (.*?)\s*$', result.stdout, re.M)
    if len(paths) != 1:
        raise ValueError('launchd job has no unique plist path')
    path = Path(paths[0])
    if not path.is_absolute() or path.is_symlink():
        raise ValueError('invalid job plist path')
    with path.open('rb') as stream:
        spec = plistlib.load(stream)
    verify_supervisor(label, pid, result.stdout, spec, path, DEPLOY)


def approval_record(instance_id, approved_by, reason, pull_request, session, thread, allow_active, now, allow_restart=False):
    stamp = lambda moment: moment.strftime('%Y-%m-%dT%H:%M:%SZ')
    return {
        'schemaVersion': 1,
        'approvalId': f"{now.strftime('%Y%m%dT%H%M%SZ')}-{uuid.uuid4().hex[:12]}",
        'decision': 'approve',
        'action': 'gateway-restart',
        'instanceId': instance_id,
        'approvedBy': approved_by,
        'reason': reason,
        'allowActiveSessions': allow_active,
        'allowRestart': allow_restart,
        'provenance': {'initiatingSession': session, 'initiatingThread': thread, 'pullRequest': pull_request},
        'approvedAt': stamp(now),
        'expiresAt': stamp(now + timedelta(minutes=30)),
    }


def write_approval(manifest, args):
    thread = f'slack:{args.channel}:{args.thread}'
    record = approval_record(manifest['id'], args.approved_by, args.reason, args.pr, args.session, thread,
                             args.allow_active_sessions, datetime.now(timezone.utc), args.allow_restart)
    if not all(record[key] for key in ('approvedBy', 'reason')) or not all(record['provenance'].values()):
        raise ValueError('approver, reason, PR, session and thread are required')
    path = Path(manifest['paths']['dataRoot']) / 'operations/control/restart-approvals/pending' / f"{record['approvalId']}.json"
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), 'w') as stream:
        json.dump(record, stream, indent=2)
    return path


DOMAIN = f'gui/{os.getuid()}'
CTL = '/bin/launchctl'


def save(path, value):
    temp = path.with_suffix('.tmp')
    temp.write_text(json.dumps(value, indent=2) + '\n')
    temp.replace(path)


def submit(framework, instance, approval, version=None, label=None, *, agent=None, channel=None):
    framework, instance, approval = (Path(value).resolve(strict=True) for value in (framework, instance, approval))
    deploy = DEPLOY
    if framework != deploy.parent.parent:
        raise ValueError('run the launcher from the framework checkout being deployed')
    manifest = load_manifest(instance)
    paths = manifest['paths']
    declarations = (read(instance / name) for name in manifest.get('channels', []))
    slack = next((item for item in declarations if item.get('adapter') == 'slack' and item.get('enabled')), {})
    accounts = [name for name, account in slack.get('accounts', {}).items() if account.get('enabled', True)]
    if agent not in accounts:
        raise ValueError('the reporting agent must have an enabled Slack account')
    channel = slack.get('registry', {}).get('ops', {}).get('channelId') or channel
    if not re.fullmatch(r'[CDG][A-Z0-9]+', channel or ''):
        raise ValueError('invalid report channel')
    label = label or PREFIX + uuid.uuid4().hex
    directory = Path(paths['dataRoot']) / 'generated/reports/deploy-jobs' / label
    directory.mkdir(parents=True, mode=0o700)
    revisions = {key: subprocess.run(['git', '-C', str(repo), 'rev-parse', 'HEAD'],
                                      capture_output=True, text=True, check=True).stdout.strip()
                 for key, repo in [('frameworkRevision', framework), ('instanceRevision', instance)]}
    save(directory / 'request.json', dict(data=paths['dataRoot'], runtime=paths['runtimeRoot'],
         approval=approval.stem, agent=agent, channel=channel, accounts=accounts, revisions=revisions,
         changes=merged_changes(framework, instance, manifest)))

    # Only the observer has a timer. Arm it before the deploy can stop its caller.
    observer = label + '.verify'
    check_spec = {
        'Label': observer, 'StartInterval': 60, 'KeepAlive': False,
        'ProgramArguments': ['/usr/bin/python3', str(Path(__file__).resolve()), 'verify', str(directory)],
        'EnvironmentVariables': {'PATH': '/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin'},
        'StandardErrorPath': str(directory / 'verify.log'),
    }
    for name, spec in [('verify', check_spec), ('job', job_spec(label, deploy, framework, instance, approval, directory, version))]:
        path = directory / f'{name}.plist'
        path.write_bytes(plistlib.dumps(spec))
        path.chmod(0o600)
    subprocess.run([CTL, 'bootstrap', DOMAIN, str(directory / 'verify.plist')], check=True)
    try:
        subprocess.run([CTL, 'bootstrap', DOMAIN, str(directory / 'job.plist')], check=True)
    except (OSError, subprocess.CalledProcessError):
        subprocess.run([CTL, 'bootout', f'{DOMAIN}/{observer}'], check=True)
        raise
    return {'label': label, 'report': str(directory), 'state': 'submitted', 'wake': observer}


def merged_changes(framework, instance, manifest):
    """Commit subjects this deploy adds to the active runtime, or None when they cannot be read.

    A first deploy has no active runtime and must still be able to proceed.
    """
    try:
        active = json.loads((Path(manifest['paths']['runtimeRoot']) / 'current/manifest.json').read_text())
        return [subject for checkout, key in ((framework, 'frameworkRevision'), (instance, 'instanceRevision'))
                for subject in subprocess.run(
                    ['git', '-C', str(checkout), 'log', '--format=%s', f'{active[key]}..HEAD'],
                    capture_output=True, text=True, check=True).stdout.splitlines()]
    except (OSError, KeyError, ValueError, subprocess.CalledProcessError):
        return None


def read(path):
    return json.loads(path.read_text())


def gateway(*args):
    result = subprocess.run([OPENCLAW, 'gateway', *args, '--json'], timeout=35,
                            capture_output=True, text=True, check=True)
    return json.loads(result.stdout)


def inspect_deploy(directory, request, code):
    """Fail closed. Never put raw CLI output, configuration or arbitrary log lines in Slack."""
    current = Path(request['runtime']) / 'current'
    verdict = {'state': 'failed', 'exitCode': code, 'reason': 'Deployment did not complete.'}
    try:
        stdout = (directory / 'stdout.log').read_text(errors='replace')
        stderr = (directory / 'stderr.log').read_text(errors='replace')
        line = re.search(r'^Deploy complete: path=(switch|reload|restart) gateway=(\S+) .* Report: (.+)$', stdout, re.M)
        if code != 0 or not line:
            if 'Deploy refused: this change needs a gateway restart' in stderr:
                verdict['reason'] = 'A restart requires approval. Nothing changed.'
            elif code:
                verdict['reason'] = f'Deployment exited with status {code}.'
            else:
                verdict['reason'] = 'Deployment completion could not be confirmed.'
            return verdict
        path, continuity, report = line.groups()
        verdict.update(path=path, report=report, reason='The active build does not match this deployment.')
        active = read(current / 'manifest.json')
        verdict['active'] = {key: active.get(key) for key in request['revisions']}
        activation = Path(request['data']) / 'operations/deploy-transactions' / f"openclaw-{active['buildId']}" / 'activation'
        if (verdict['active'] != request['revisions'] or str(activation) != report
                or read(activation / 'restart-approval.json')['approvalId'] != request['approval']):
            return verdict
        verdict['reason'] = 'Gateway health could not be confirmed.'
        status = gateway('status', '--require-rpc')
        if status['rpc']['ok'] is not True or status['service']['loaded'] is not True:
            return verdict
        pid = status['service']['runtime']['pid']
        if not pid:
            return verdict
        verdict.update(pid=pid, reason='Gateway continuity could not be confirmed.')
        if path == 'restart':
            if continuity != 'restarted' or read(activation / 'gateway-status.json')['service']['runtime']['pid'] != pid:
                return verdict
        else:
            result = read(activation / 'result.json')
            before, after = result['gatewayBefore'], result['gatewayAfter']
            if (path != result['path'] or continuity != 'same' or result['gateway'] != 'same'
                    or not before['started'] or before['started'] != after['started']
                    or not before['pid'] == after['pid'] == pid or after['uptimeMs'] < before['uptimeMs']):
                return verdict
            verdict['started'] = after['started']
            if result['plugins'] not in (('pending', 'applied') if path == 'reload' else ('untouched',)):
                return verdict
        verdict['reason'] = 'Slack account health could not be confirmed.'
        rows = gateway('call', 'channels.status')['channelAccounts']['slack']
        healthy = {row['accountId'] for row in rows if row.get('running') is True and row.get('connected') is True
                   and row.get('enabled', True) and row.get('configured', True)}
        missing = sorted(set(request['accounts']) - healthy)
        if missing:
            verdict.update(disconnected=missing, reason='Slack is not connected: ' + ', '.join(missing))
            return verdict
        if 'A local service did not restart:' in stderr:
            verdict['reason'] = 'A local service failed to restart.'
            return verdict
        if path == 'reload':
            verdict['reason'] = 'Gateway configuration could not be verified.'
            config = gateway('call', 'config.get')
            if not config['configRevisionHash']:
                return verdict
            if config['configRevisionHash'] != config['appliedConfigHash']:
                verdict.update(state='pending', reason='The gateway has not applied the new settings yet.')
                return verdict
        verdict.update(state='success', reason='The gateway restarted.' if path == 'restart' else 'The gateway kept running.')
    except (OSError, KeyError, TypeError, ValueError, AttributeError, subprocess.SubprocessError) as error:
        verdict['error'] = type(error).__name__
    return verdict


# Use the adapter directly, not the gateway. The wrapper resolves only the reporting account's bot reference.
POST = """
const {slackApi} = await import(process.argv[1]);
const result = await slackApi('chat.postMessage', process.env.DEPLOY_SLACK_TOKEN, JSON.parse(process.argv[2]));
console.log(JSON.stringify({channel: result.channel, ts: result.ts}));
"""


def post(request, message, thread=None):
    current = (Path(request['runtime']) / 'current').resolve()
    ops = current / 'framework/ops'
    config = read(current / 'config/openclaw/openclaw.json')
    ref = config['channels']['slack']['accounts'][request['agent']]['botToken']
    bootstrap = config['secrets']['providers'][ref['provider']]['env']['HUMANWARE_DOPPLER_ENV_FILE']
    if ref['source'] != 'exec' or not re.fullmatch(r'[\w-]+/[\w-]+', ref['id']):
        raise ValueError('invalid Slack secret reference')
    key = request['approval'] + (':reply' if thread else ':root')
    payload = dict(channel=request['channel'], text=message, thread_ts=thread, mrkdwn=False, parse='none',
                   unfurl_links=False, unfurl_media=False, client_msg_id=str(uuid.uuid5(uuid.NAMESPACE_URL, key)))
    command = [str(ops / 'openclaw/runtime/secret-env-exec.sh'), 'DEPLOY_SLACK_TOKEN=' + ref['id'],
               '--', 'node', '--input-type=module', '-e', POST,
               (ops / 'openclaw/plugins/run-signature/slack-runtime.mjs').as_uri(), json.dumps(payload)]
    result = subprocess.run(command, capture_output=True, text=True, timeout=40, check=True,
                            env={**os.environ, 'HUMANWARE_DOPPLER_ENV_FILE': bootstrap})
    receipt = json.loads(result.stdout)
    if receipt['channel'] != request['channel'] or not re.fullmatch(r'\d{10}\.\d{6}', receipt['ts']):
        raise ValueError('missing Slack confirmation')
    return receipt['ts']


def deliver(directory, request, verdict):
    path = directory / 'delivery.json'
    sent = read(path) if path.exists() else {}
    changes = request['changes']
    title = changes[0] if changes else ('Rebuild' if changes == [] else 'Changes unavailable')
    state = verdict['state']
    failed = 'Helm deploy failed' if verdict.get('exitCode') else 'Helm deploy check failed'
    prefix = {'success': 'Helm deploy', 'failed': failed, 'pending': 'Helm deploy pending'}
    if 'root' not in sent:
        sent['root'] = post(request, f'{prefix[state]}: {title}'[:120])
        save(path, sent)
    if 'reply' not in sent:
        detail = '; '.join(changes)[:2800] if changes else title
        action = 'Nothing to do.' if state == 'success' else f'Review the deployment report: {directory}'
        sent['reply'] = post(request, f"{detail}\n{verdict['reason']}\n{action}", sent['root'])
        save(path, sent)
    if 'status' not in sent:
        status = 'closed' if state == 'success' else 'act'
        script = Path(request['runtime']) / 'current/framework/ops/channels/slack-root-status.mjs'
        subprocess.run(['node', str(script.resolve()), request['data'], request['channel'], sent['root'], status, request['agent']],
                       check=True, timeout=30)
        sent['status'] = status
        save(path, sent)


def verify(directory):
    if not re.fullmatch(re.escape(PREFIX) + r'[0-9a-f]{32}', directory.name):
        raise ValueError('invalid deploy directory')
    target = f'{DOMAIN}/{directory.name}'
    request = read(directory / 'request.json')
    path = directory / 'verdict.json'
    verdict = read(path) if path.exists() else {}
    if not verdict.get('final'):
        job = subprocess.run([CTL, 'print', target], capture_output=True, text=True, timeout=10)
        attempts = verdict.get('attempts', 0) + 1
        if job.returncode == 113:
            verdict = dict(state='failed', exitCode=None, missing=True,
                           reason='The deployment job disappeared before its exit could be verified.')
        else:
            job.check_returncode()
            state = re.search(r'^\s*state = (.+)$', job.stdout, re.M)
            if not state or state[1].strip() not in ('not running', 'exited'):
                return
            code = re.search(r'^\s*last exit code = (-?\d+)', job.stdout, re.M)
            verdict = inspect_deploy(directory, request, int(code[1]) if code else None)
        limit = {'success': 1, 'failed': 3, 'pending': 30}[verdict['state']]
        verdict.update(attempts=attempts, final=attempts >= limit or bool(verdict['exitCode']))
        save(path, verdict)
        if not verdict['final']:
            return
    # Retries after this point only resume unconfirmed steps, even if another build is now active.
    deliver(directory, request, verdict)
    if not verdict.get('missing'):
        result = subprocess.run([CTL, 'bootout', target], capture_output=True, text=True, timeout=10)
        if result.returncode != 113:  # launchd: service already gone
            result.check_returncode()
    subprocess.run([CTL, 'bootout', target + '.verify'], check=True, timeout=10)


def launch(args):
    instance = Path(args.instance).resolve(strict=True)
    manifest = load_manifest(instance)
    if args.agent not in manifest.get('agents', []):
        raise ValueError(f"--agent must be one of the instance agents: {', '.join(manifest.get('agents', []))}")
    approval = write_approval(manifest, args)
    try:
        result = submit(args.framework, instance, approval, args.openclaw_version, agent=args.agent, channel=args.channel)
    except Exception:
        approval.unlink(missing_ok=True)
        raise
    print(json.dumps(result))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    launch_command = commands.add_parser(
        'launch', help="record the current human approval and start an independent one-shot deploy")
    launch_command.add_argument('framework')
    launch_command.add_argument('instance')
    launch_command.add_argument('--approved-by', required=True)
    launch_command.add_argument('--reason', required=True)
    launch_command.add_argument('--pr', required=True)
    launch_command.add_argument('--agent', required=True, help='an agent id from the instance manifest')
    launch_command.add_argument('--channel', required=True)
    launch_command.add_argument('--session', required=True)
    launch_command.add_argument('--thread', required=True)
    launch_command.add_argument('--allow-restart', action='store_true',
                                help='let this deploy restart the gateway when the change needs it, only on explicit human '
                                     'approval of that restart; without it such a deploy is refused with nothing changed')
    launch_command.add_argument('--allow-active-sessions', action='store_true',
                                help='let a restart interrupt sessions that are still running')
    launch_command.add_argument('--openclaw-version')
    supervisor = commands.add_parser('check')
    supervisor.add_argument('pid', type=int)
    supervisor.add_argument('supervisor')
    observer = commands.add_parser('verify', help='verify and report an exited one-shot deploy')
    observer.add_argument('directory', type=Path)
    args = parser.parse_args()
    try:
        if args.command == 'launch':
            launch(args)
        elif args.command == 'verify':
            verify(args.directory)
        else:
            check(args.pid, args.supervisor)
    except (ValueError, OSError, KeyError, subprocess.SubprocessError) as error:
        if args.command == 'verify':
            print(f'Deploy check will retry: {type(error).__name__}', file=sys.stderr)
        else:
            print(f'Deploy refused: {error}', file=sys.stderr)
        return 2
    return 0


if __name__ == '__main__':
    sys.exit(main())
