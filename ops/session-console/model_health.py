"""Smoke-test approved models via the active gateway. No prompts or errors in the feed."""
import json
import os
from pathlib import Path
import subprocess
import sys
import time
import uuid

RUNTIME = Path(__file__).resolve().parents[3]
TTL = 12 * 3600


def targets(roles):
    return sorted({(role['name'].split('.')[0], c['model'])
                   for role in roles if not role['fixed'] and '.' in role['name']
                   for c in role['choices']})


def probe(agent, model, run=subprocess.run):
    start = time.monotonic()
    actual, status = None, 'failed'
    try:
        proc = run(['openclaw', 'agent', '--agent', agent,
                    '--session-key', f'agent:{agent}:helm-probe:{uuid.uuid4()}',
                    '--model', model, '--thinking', 'low', '--timeout', '45', '--json',
                    '--message', 'Synthetic route check. No tools or side effects. Reply only HELM_OK.'],
                   capture_output=True, text=True, timeout=60)
        if not proc.returncode:
            data = json.loads(proc.stdout)
            result = data['result']
            meta = result['meta']['agentMeta']
            if data['status'] == 'ok' and result['payloads'][0]['text'].strip() == 'HELM_OK':
                actual = meta['provider'] + '/' + meta['model']
                status = 'ok' if actual == model else 'substituted'
    except subprocess.TimeoutExpired:
        status = 'timeout'
    except (KeyError, IndexError, AttributeError, TypeError, json.JSONDecodeError):
        status = 'unverified'
    return dict(status=status, actual=actual, at=int(time.time()), ms=round((time.monotonic()-start)*1000))


def key(agent, model):
    return agent + ':' + model


def select(role, health, now):
    """Only skip on fresh negative evidence; never rerun work after dispatch."""
    if role['fixed'] or '.' not in role['name']:
        raise ValueError('Not an agent model route')
    agent = role['name'].split('.')[0]
    for choice in role['choices']:
        entry = health.get(key(agent, choice['model']))
        if not entry or not 0 <= now - entry['at'] < TTL or entry['status'] == 'ok':
            return choice
    raise RuntimeError('All approved models failed for ' + role['name'])


def check(roles, previous, test=probe):
    current = {}
    changes = []
    for agent, model in targets(roles):
        k = key(agent, model)
        entry = current[k] = test(agent, model)
        before = previous.get(k, {}).get('status', 'ok')
        if before != entry['status']:
            changes.append(k + ' ' + entry['status'] + (' via ' + entry['actual'] if entry['actual'] else ''))
    return current, changes


def main():
    roles = json.loads((RUNTIME / 'config/model-roles.json').read_text())
    root = Path(json.loads((RUNTIME / 'config/instance.json').read_text())['paths']['dataRoot'])
    feed = root / 'generated/sessions'
    path = feed / 'model-health.json'
    health = json.loads(path.read_text()) if path.exists() else {}
    if len(sys.argv) == 3 and sys.argv[1] in ('resolve', 'run'):
        role = next(r for r in roles if r['name'] == sys.argv[2])
        selected = select(role, health, time.time())
        if sys.argv[1] == 'run':
            # Only new, standalone turns. Never replay a task on an ambiguous failure.
            agent = role['name'].split('.')[0]
            os.execvp('openclaw', ['openclaw', 'agent', '--agent', agent,
                      '--session-key', f'agent:{agent}:helm-role:{uuid.uuid4()}',
                      '--model', selected['model'], '--thinking', role['choices'][0].get('thinking') or 'low',
                      '--message-file', '-', '--json'])
        print(json.dumps(selected))
        return
    if sys.argv[1:] != ['check']:
        raise SystemExit('Use check, resolve AGENT.ROLE or run AGENT.ROLE < prompt')
    current, changes = check(roles, health)
    if not current:
        raise SystemExit('No testable routes')
    feed.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix('.' + str(uuid.uuid4()))
    with tmp.open('x') as handle:
        os.fchmod(handle.fileno(), 0o600)
        json.dump(current, handle)
    tmp.replace(path)
    (feed / '.changed').touch()
    print('; '.join(changes))


if __name__ == '__main__':
    main()
