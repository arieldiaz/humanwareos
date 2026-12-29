import json
from pathlib import Path
import subprocess
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import model_health as h

ROLE = dict(name='agent.small', fixed=False, choices=[dict(model='p/a'), dict(model='p/b')])


class Routing(unittest.TestCase):
    def test_failover_recovery_and_expiry(self):
        def outage(agent, model):
            return dict(at=50, status='failed' if model == 'p/a' else 'ok', actual=None)
        health, changes = h.check([ROLE, ROLE], {}, outage)
        self.assertEqual(changes, ['agent:p/a failed'])
        self.assertEqual(h.check([ROLE], health, outage)[1], [])
        self.assertEqual(h.select(ROLE, health, 52)['model'], 'p/b')
        self.assertEqual(h.select(ROLE, health, h.TTL+50)['model'], 'p/a')
        recovered, changes = h.check([ROLE], health, lambda *args: outage('agent', 'p/b'))
        self.assertEqual(changes, ['agent:p/a ok'])
        self.assertEqual(h.select(ROLE, recovered, 52)['model'], 'p/a')
        health['agent:p/b']['status'] = 'timeout'
        with self.assertRaises(RuntimeError):
            h.select(ROLE, health, 52)

    def test_no_false_green_or_output_leak(self):
        def run(args, **kwargs):
            self.assertNotIn('--deliver', args)
            self.assertIn('--session-key', args)
            data = dict(status='ok', result=dict(payloads=[dict(text='HELM_OK')],
                        meta=dict(agentMeta=dict(provider='p', model='b'))))
            return subprocess.CompletedProcess(args, 0, json.dumps(data), 'PRIVATE')
        result = h.probe('agent','p/a',run)
        self.assertEqual(result['status'], 'substituted')
        self.assertNotIn('PRIVATE', str(result))
        self.assertEqual(h.probe('agent','p/b',run)['status'], 'ok')
        fail = lambda *a, **kw: subprocess.CompletedProcess([], 1, '', 'PRIVATE')
        self.assertEqual(h.probe('agent','p/b',fail)['status'], 'failed')

    def test_pinned_auth_is_never_probed_by_bare_model(self):
        self.assertEqual(h.targets([dict(ROLE, fixed=True)]), [])
