import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';

// The Devices page (services/voice-intake/devices/): its pure logic, and the markup's contract.
const {MAC_SCHEME, PHONE_SCHEME, pairingLink, revokeQuestion, rows, timeLeft} = await import('./devices/view.js');
const {encodeQr} = await import('./devices/qr.js');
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

test('the phone\'s link is the same link under the iOS scheme, and its code fits a phone\'s scanner', () => {
  const pair = 'https://os.example.test/voice-intake/devices/pair';
  const link = pairingLink(pair, TICKET, CAPTURE, PHONE_SCHEME);
  assert.equal(PHONE_SCHEME, 'humanwareos-ios');
  assert.equal(link, pairingLink(pair, TICKET, CAPTURE).replace(MAC_SCHEME, PHONE_SCHEME));
  const parsed = new URL(link);
  assert.deepEqual([parsed.protocol, parsed.host, parsed.searchParams.get('url'), parsed.searchParams.get('capture'), parsed.searchParams.get('ticket')],
    ['humanwareos-ios:', 'pair', pair, CAPTURE, TICKET]);
  assert.equal(pairingLink('http://os.example.test/p', TICKET, CAPTURE, PHONE_SCHEME), null);
  const qr = encodeQr(link);
  assert.ok(qr.version <= 12, `version ${qr.version}`);
  assert.equal(qr.modules.length, qr.size);
});

test('the QR script the page serves is the private domain\'s own, byte for byte', () => {
  // The service is built apart from surfaces/domain, so it carries a copy; this keeps the copy from drifting.
  assert.equal(read('qr.js'), readFileSync(new URL('../../surfaces/domain/enroll/qr.js', import.meta.url), 'utf8'));
});

test('a ticket\'s time left counts down as minutes and seconds and ends at expiry', () => {
  const expires = Date.parse('2026-12-22T12:05:00Z');
  assert.equal(timeLeft(expires, Date.parse('2026-12-22T12:00:00Z')), '5:00');
  assert.equal(timeLeft(expires, Date.parse('2026-12-22T12:00:00.400Z')), '5:00');
  assert.equal(timeLeft(expires, Date.parse('2026-12-22T12:04:51Z')), '0:09');
  assert.equal(timeLeft(expires, expires), null);
  assert.equal(timeLeft(expires, expires + 1000), null);
  assert.equal(timeLeft(Date.parse('not a date'), 0), null);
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
  assert.match(html, /<button id="add-phone" type="button" disabled>Add a phone or tablet<\/button>/);
  assert.match(html, /<section id="phone"[^>]* hidden>\s*<canvas id="phone-code"/, 'the code starts hidden');
  assert.match(html, /<script type="module" src="devices.js"><\/script>/);
  assert.match(html, /<meta name="referrer" content="no-referrer">/);
  assert.doesNotMatch(html, /<script>|style=|https?:\/\//, 'no inline script or style and no other origin');
  const script = read('devices.js');
  assert.doesNotMatch(script, /innerHTML|insertAdjacentHTML|document\.write/);
  assert.match(script, /fetch\('list'/);
  assert.match(script, /post\('ticket'/);
  assert.match(script, /post\('revoke'/);
  assert.match(script, /pairingLink\(.*PHONE_SCHEME\)/, 'the phone\'s code uses the phone\'s scheme');
  assert.match(script, /from '\.\/qr\.js'/, 'drawn by the page\'s own script, not another origin');
  assert.match(script, /pagehide/, 'the code goes when the page does');
  assert.match(script, /window\.confirm\(revokeQuestion/, 'revoking asks first');
  assert.match(script, /'content-type': 'application\/json'/, 'requests a page elsewhere could not send without a preflight');
  // The page's visual language is the enroll page's.
  const tokens = (css) => css.match(/--[a-z]+:#[0-9a-f]+/g);
  assert.deepEqual(tokens(read('devices.css')), tokens(readFileSync(new URL('../../surfaces/domain/enroll/enroll.css', import.meta.url), 'utf8')));
});
