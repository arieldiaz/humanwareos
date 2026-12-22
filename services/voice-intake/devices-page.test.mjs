import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';

// The Devices page (services/voice-intake/devices/): its pure logic, and the markup's contract.
const {MAC_SCHEME, pairingLink, revokeQuestion, rows} = await import('./devices/view.js');
const read = (name) => readFileSync(new URL(`./devices/${name}`, import.meta.url), 'utf8');
const TICKET = 'A'.repeat(43);

const CAPTURE = 'https://intake.example.test/device/capture';

test('the pairing link carries the https pairing and capture addresses and the ticket, and nothing else', () => {
  const link = pairingLink('https://os.example.test/voice-intake/devices/pair', TICKET, CAPTURE);
  assert.equal(link, `${MAC_SCHEME}://pair?url=https%3A%2F%2Fos.example.test%2Fvoice-intake%2Fdevices%2Fpair&capture=https%3A%2F%2Fintake.example.test%2Fdevice%2Fcapture&ticket=${TICKET}`);
  const parsed = new URL(link);
  assert.deepEqual([parsed.protocol, parsed.host, parsed.searchParams.get('url'), parsed.searchParams.get('capture'), parsed.searchParams.get('ticket')],
    ['humanwareos-mac:', 'pair', 'https://os.example.test/voice-intake/devices/pair', CAPTURE, TICKET]);
  for (const [url, ticket, capture] of [['http://os.example.test/p', TICKET, CAPTURE], ['https://user:pw@os.example.test/p', TICKET, CAPTURE], ['not a url', TICKET, CAPTURE],
    ['https://os.example.test/p', 'short', CAPTURE], ['https://os.example.test/p', `${TICKET}&url=https://evil.example`, CAPTURE],
    ['https://os.example.test/p', TICKET, 'http://intake.example.test/device/capture'], ['https://os.example.test/p', TICKET, undefined]]) {
    assert.equal(pairingLink(url, ticket, capture), null, `${url} ${ticket} ${capture}`);
  }
});

test('each device row names it, its model, when it paired and last sent, and whether it is revoked', () => {
  const [active, never, revoked] = rows([
    {id: 'a', name: 'Test Mac', model: 'Mac15,3', pairedAt: '2026-12-01T15:00:00Z', lastCaptureAt: '2026-12-20T18:30:00Z', revokedAt: null},
    {id: 'b', name: 'Spare Mac', model: 'Mac14,2', pairedAt: '2026-12-02T15:00:00Z', lastCaptureAt: null, revokedAt: null},
    {id: 'c', name: 'Old Mac', model: 'Mac13,1', pairedAt: '2026-11-01T15:00:00Z', lastCaptureAt: null, revokedAt: '2026-12-03T15:00:00Z'},
  ], 'en-US');
  assert.match(active.detail, /^Mac15,3 · Paired Dec 1, 2026, .+ · Last capture Dec 20, 2026, .+$/);
  assert.equal(active.revoked, null);
  assert.match(never.detail, /· No captures yet$/);
  assert.match(revoked.revoked, /^Revoked Dec 3, 2026/);
  assert.deepEqual(rows(undefined), []);
  assert.equal(revokeQuestion('Test Mac'), 'Revoke Test Mac? Its next capture will be refused, and it has to be paired again to send.');
});

test('the page loads only its own files and builds every device row as text, never markup', () => {
  const html = read('index.html');
  assert.match(html, /<button id="add" class="primary" type="button" disabled>Add this Mac<\/button>/);
  assert.match(html, /<script type="module" src="devices.js"><\/script>/);
  assert.match(html, /<meta name="referrer" content="no-referrer">/);
  assert.doesNotMatch(html, /<script>|style=|https?:\/\//, 'no inline script or style and no other origin');
  const script = read('devices.js');
  assert.doesNotMatch(script, /innerHTML|insertAdjacentHTML|document\.write/);
  assert.match(script, /fetch\('list'/);
  assert.match(script, /post\('ticket'/);
  assert.match(script, /post\('revoke'/);
  assert.match(script, /window\.confirm\(revokeQuestion/, 'revoking asks first');
  assert.match(script, /'content-type': 'application\/json'/, 'requests a page elsewhere could not send without a preflight');
  // The page's visual language is the enroll page's.
  const tokens = (css) => css.match(/--[a-z]+:#[0-9a-f]+/g);
  assert.deepEqual(tokens(read('devices.css')), tokens(readFileSync(new URL('../../surfaces/domain/enroll/enroll.css', import.meta.url), 'utf8')));
});
