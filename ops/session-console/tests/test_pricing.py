import copy
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import pricing as P

# Synthetic rates: one model whose price changes on 2026-03-01.
TABLE = {'basis': P.BASIS, 'currency': 'USD', 'unit': 'per-million-tokens', 'models': {
    'model-a': [
        {'effectiveFrom': '2026-01-01', 'input': 2, 'output': 10, 'cacheRead': 0.2, 'cacheWrite': 2.5, 'source': 'synthetic'},
        {'effectiveFrom': '2026-03-01', 'input': 4, 'output': 20, 'cacheRead': 0.4, 'cacheWrite': 5, 'source': 'synthetic'},
    ],
}}
TOKENS = {'input': 1_000_000, 'output': 100_000, 'cacheRead': 2_000_000, 'cacheWrite': 400_000}


def report(model='provider/model-a', tokens=TOKENS, **updates):
    return dict({'status': 'unavailable', 'usageId': 'call-1', 'model': model, 'tokens': dict(tokens)}, **updates)


class PricingTest(unittest.TestCase):
    def test_amount_is_each_token_class_at_its_own_rate(self):
        priced = P.price(report(), '2026-01-15T12:00:00Z', TABLE)
        # 1M*2 + 0.1M*10 + 2M*0.2 + 0.4M*2.5, per million tokens.
        self.assertEqual((priced['status'], priced['amount'], priced['currency']), ('estimated', 4.4, 'USD'))
        self.assertEqual(priced['basisRef'], {'type': 'rate', 'id': 'list-price:model-a:2026-01-01'})
        self.assertEqual(priced['tokens'], TOKENS)
        self.assertEqual(P.price(report(model='model-a'), '2026-01-15T12:00:00Z', TABLE)['amount'], 4.4)
        self.assertEqual(P.price(report(tokens={key: 0 for key in TOKENS}), '2026-01-15T12:00:00Z', TABLE)['amount'], 0)

    def test_rate_in_effect_on_the_usage_date_applies(self):
        for day, expected, row in (('2026-01-01', 4.4, '2026-01-01'), ('2026-02-28', 4.4, '2026-01-01'),
                                   ('2026-03-01', 8.8, '2026-03-01'), ('2027-06-30', 8.8, '2026-03-01')):
            priced = P.price(report(), f'{day}T00:00:00Z', TABLE)
            self.assertEqual((priced['amount'], priced['basisRef']['id']), (expected, f'list-price:model-a:{row}'))
        # History before the first row is never priced backward.
        self.assertIsNone(P.rate('model-a', '2025-12-31', TABLE))
        self.assertEqual(P.price(report(), '2025-12-31T23:59:59Z', TABLE)['status'], 'unavailable')

    def test_a_row_ends_on_its_last_day_inclusive_and_later_usage_stays_unavailable(self):
        table = copy.deepcopy(TABLE)
        table['models']['model-a'][1]['effectiveUntil'] = '2026-03-31'
        self.assertEqual(P.price(report(), '2026-03-31T23:59:59Z', table)['amount'], 8.8)
        self.assertIsNone(P.rate('model-a', '2026-04-01', table))
        self.assertEqual(P.price(report(), '2026-04-01T00:00:00Z', table)['status'], 'unavailable')
        # A later published row prices later usage again.
        table['models']['model-a'].append(dict(table['models']['model-a'][0], effectiveFrom='2026-05-01', input=1))
        self.assertIsNone(P.rate('model-a', '2026-04-30', table))
        self.assertEqual(P.rate('model-a', '2026-05-01', table)['input'], 1)
        # The shipped promotional price ends on its published last day.
        sol = P.TABLE['models']['gpt-5.6-sol']
        self.assertEqual([row.get('effectiveUntil') for row in sol], ['2026-11-30'])
        self.assertIsNotNone(P.rate('gpt-5.6-sol', '2026-11-30'))
        self.assertIsNone(P.rate('gpt-5.6-sol', '2026-12-01'))

    def test_missing_tokens_or_price_stay_unavailable(self):
        partial = {key: TOKENS[key] for key in ('input', 'output')}
        for cost in (report(model='provider/unpriced-model'), report(model=None), report(tokens=partial),
                     report(tokens={'total': 500}), report(tokens={})):
            priced = P.price(cost, '2026-01-15T12:00:00Z', TABLE)
            self.assertEqual(priced, cost)
            self.assertNotIn('amount', priced)
        exact = report(status='exact', amount=1.5, currency='USD', basisRef={'type': 'event', 'id': 'provider-report'})
        self.assertEqual(P.price(exact, '2026-01-15T12:00:00Z', TABLE), exact)

    def test_a_local_provider_is_priced_at_zero_whatever_tokens_it_reports(self):
        table = dict(TABLE, localProviders={'ollama': 'Ollama on the instance host'})
        for tokens in ({'input': 900, 'output': 100}, {}, TOKENS):
            priced = P.price(report(model='ollama/qwen3-coder:30b', tokens=tokens), '2026-01-15T12:00:00Z', table)
            self.assertEqual((priced['status'], priced['amount'], priced['currency'], priced['basisRef']),
                             ('estimated', 0.0, 'USD', {'type': 'rate', 'id': 'local:ollama'}))
            self.assertEqual(priced['tokens'], tokens)
        # Only a provider prefix the table declares is local; the same model name elsewhere is unpriced.
        for model in ('qwen3-coder:30b', 'openrouter/qwen3-coder:30b', 'ollama/', None):
            self.assertIsNone(P.local_provider(model, table))
            self.assertEqual(P.price(report(model=model), '2026-01-15T12:00:00Z', table)['status'], 'unavailable')
        self.assertIsNone(P.local_provider('ollama/qwen3-coder:30b', TABLE))
        self.assertEqual(P.local_provider('ollama/qwen3-coder:30b'), 'ollama')
        exact = report(model='ollama/qwen3-coder:30b', status='exact', amount=1.5, currency='USD', basisRef={'type': 'event', 'id': 'provider-report'})
        self.assertEqual(P.price(exact, '2026-01-15T12:00:00Z', table), exact)

    def test_one_hour_cache_writes_are_priced_at_their_own_rate_or_stay_unavailable(self):
        table = copy.deepcopy(TABLE)
        table['models']['model-a'][0]['cacheWrite1h'] = 4
        tokens = dict(TOKENS, cacheWrite1h=500_000)
        priced = P.price(report(tokens=tokens), '2026-01-15T12:00:00Z', table)
        self.assertEqual((priced['status'], priced['amount'], priced['tokens']), ('estimated', 6.4, tokens))  # the 4.4 above, plus 0.5M*4
        # The later row has no 1-hour rate, so a report with 1-hour writes is not priced; one without them still is.
        self.assertEqual(P.price(report(tokens=tokens), '2026-03-15T12:00:00Z', table)['status'], 'unavailable')
        self.assertEqual(P.price(report(), '2026-03-15T12:00:00Z', table)['amount'], 8.8)
        self.assertEqual(P.price(report(tokens=dict(tokens, cacheWrite1h=1.5)), '2026-01-15T12:00:00Z', table)['status'], 'unavailable')
        self.assertEqual(P.price(report(tokens=tokens), '2026-01-15T12:00:00Z', TABLE)['status'], 'unavailable')

    def test_the_one_hour_rate_is_validated_and_published_for_anthropic_models(self):
        def load(rate):
            table = copy.deepcopy(TABLE)
            table['models']['model-a'][0]['cacheWrite1h'] = rate
            with tempfile.NamedTemporaryFile('w', suffix='.json') as handle:
                json.dump(table, handle)
                handle.flush()
                return P.load(handle.name)
        self.assertEqual(load(0)['models']['model-a'][0]['cacheWrite1h'], 0)
        for rate in (-1, '4', None, True):
            with self.assertRaises(ValueError):
                load(rate)
        # Published as twice the base input price for every Anthropic row, and for no other.
        for model, rows in P.TABLE['models'].items():
            for row in rows:
                self.assertEqual(row.get('cacheWrite1h'), 2 * row['input'] if row['source'] == 'anthropic' else None, model)

    def test_shipped_table_states_its_basis_and_rejects_ambiguous_rows(self):
        self.assertEqual((P.TABLE['basis'], P.TABLE['currency']), ('api-list-price-equivalent', 'USD'))
        self.assertTrue(all(row.get('verified') for rows in P.TABLE['models'].values() for row in rows))

        def load(change):
            table = copy.deepcopy(TABLE)
            change(table)
            with tempfile.NamedTemporaryFile('w', suffix='.json') as handle:
                json.dump(table, handle)
                handle.flush()
                return P.load(handle.name)

        self.assertEqual(load(lambda table: None)['models'].keys(), TABLE['models'].keys())
        for change in (lambda table: table.update(basis='invoice'),
                       lambda table: table['models']['model-a'].reverse(),
                       lambda table: table['models']['model-a'][1].update(effectiveFrom='2026-01-01'),
                       lambda table: table['models']['model-a'][0].pop('cacheWrite'),
                       lambda table: table['models']['model-a'][0].pop('source'),
                       lambda table: table['models']['model-a'][0].update(effectiveUntil='2025-12-31'),
                       lambda table: table['models']['model-a'][0].update(effectiveUntil='soon'),
                       lambda table: table['models'].update({'model-b': []})):
            with self.assertRaises(ValueError):
                load(change)


if __name__ == '__main__':
    unittest.main()
