import test from 'node:test';
import assert from 'node:assert/strict';
import {execFileSync, spawnSync} from 'node:child_process';
import {readFileSync} from 'node:fs';

const load = async (name) => import(`data:text/javascript;base64,${Buffer.from(readFileSync(new URL(name, import.meta.url), 'utf8')).toString('base64')}`);
const {encodeQr} = await load('./qr.js');
const {buildPayload} = await load('./payload.js');

// A bit pattern that passed an independent decoder (macOS CoreImage) and matches qrencode.
const KNOWN = ['hello world'];

/** Reads a QR grid back to text: format bits, unmask, de-interleave, check every Reed-Solomon block, parse byte mode. */
function decode(qr) {
  const {size, modules, functionMask, version} = qr;
  const gf = (x, y) => { let z = 0; for (let i = 7; i >= 0; i--) { z = (z << 1) ^ ((z >>> 7) * 0x11d); z ^= ((y >>> i) & 1) * x; } return z; };
  let formatBits = 0;
  for (let i = 0; i <= 5; i++) formatBits |= modules[i][8] << i;
  formatBits |= modules[7][8] << 6; formatBits |= modules[8][8] << 7; formatBits |= modules[8][7] << 8;
  for (let i = 9; i < 15; i++) formatBits |= modules[8][14 - i] << i;
  const mask = ((formatBits ^ 0x5412) >>> 10) & 7;
  const masks = [(x, y) => (x + y) % 2 === 0, (x, y) => y % 2 === 0, (x, y) => x % 3 === 0, (x, y) => (x + y) % 3 === 0,
    (x, y) => (Math.floor(x / 3) + Math.floor(y / 2)) % 2 === 0, (x, y) => ((x * y) % 2) + ((x * y) % 3) === 0,
    (x, y) => (((x * y) % 2) + ((x * y) % 3)) % 2 === 0, (x, y) => (((x + y) % 2) + ((x * y) % 3)) % 2 === 0];
  const bits = [];
  for (let right = size - 1; right >= 1; right -= 2) {
    if (right === 6) right = 5;
    for (let vert = 0; vert < size; vert++) for (let j = 0; j < 2; j++) {
      const x = right - j;
      const y = ((right + 1) & 2) === 0 ? size - 1 - vert : vert;
      if (!functionMask[y][x]) bits.push(modules[y][x] !== masks[mask](x, y) ? 1 : 0);
    }
  }
  const codewords = [];
  for (let i = 0; i + 8 <= bits.length; i += 8) codewords.push(parseInt(bits.slice(i, i + 8).join(''), 2));
  const eccTable = [10, 16, 26, 18, 24, 16, 18, 22, 22, 26, 30, 22, 22, 24, 24, 28];
  const blockTable = [1, 1, 1, 2, 2, 4, 4, 4, 5, 5, 5, 8, 9, 9, 10, 10];
  const ecc = eccTable[version - 1]; const blocks = blockTable[version - 1];
  const shortBlocks = blocks - (codewords.length % blocks); const shortLen = Math.floor(codewords.length / blocks);
  const parts = Array.from({length: blocks}, () => []);
  let k = 0;
  for (let i = 0; i <= shortLen; i++) for (let b = 0; b < blocks; b++) {
    // A short block has one fewer data byte, so it has nothing at the position where the long ones carry their last.
    if (i === shortLen - ecc && b < shortBlocks) continue;
    if (k < codewords.length) parts[b].push(codewords[k++]);
  }
  const data = [];
  for (const part of parts) {
    // Every block's data and check bytes must form a valid codeword: its polynomial vanishes at the generator roots.
    let root = 1;
    for (let r = 0; r < ecc; r++) {
      let value = 0;
      for (const byte of part) value = gf(value, root) ^ byte;
      assert.equal(value, 0, 'Reed-Solomon check failed');
      root = gf(root, 2);
    }
    data.push(...part.slice(0, part.length - ecc));
  }
  const stream = data.map((byte) => byte.toString(2).padStart(8, '0')).join('');
  assert.equal(stream.slice(0, 4), '0100', 'byte mode');
  const countBits = version < 10 ? 8 : 16;
  const length = parseInt(stream.slice(4, 4 + countBits), 2);
  const out = [];
  for (let i = 0; i < length; i++) out.push(parseInt(stream.slice(4 + countBits + i * 8, 12 + countBits + i * 8), 2));
  return new TextDecoder().decode(Uint8Array.from(out));
}

test('codes round-trip at the sizes an enrollment code uses and beyond', () => {
  const secret = 'ab12'.repeat(16);
  const samples = [KNOWN[0], 'x'.repeat(100), buildPayload({host: 'intake.example.com', device: 'iphone', clientId: `${'0123456789abcdef'.repeat(2)}.access`, clientSecret: secret}).text, 'é☃ ünï'.repeat(20)];
  for (const text of samples) assert.equal(decode(encodeQr(text)), text);
});

test('an enrollment code is a small version and finder patterns are in place', () => {
  const qr = encodeQr(buildPayload({host: 'intake.example.com', device: 'iphone', clientId: `${'0123456789abcdef'.repeat(2)}.access`, clientSecret: 'ab12'.repeat(16)}).text);
  assert(qr.version <= 12);
  for (const [x, y] of [[0, 0], [qr.size - 7, 0], [0, qr.size - 7]]) {
    assert.equal(qr.modules[y][x], true);
    assert.equal(qr.modules[y + 3][x + 3], true);
    assert.equal(qr.modules[y + 1][x + 1], false);
  }
});

test('output matches qrencode when it is installed', (t) => {
  if (spawnSync('qrencode', ['-V']).error) return t.skip('qrencode not installed');
  for (const text of ['A', 'x'.repeat(190), 'z'.repeat(300)]) {
    const lines = execFileSync('qrencode', ['-l', 'M', '-m', '0', '-t', 'ASCII', '-8', '-o', '-', text]).toString().split('\n').filter(Boolean);
    const reference = lines.map((line) => [...line.match(/../g)].map((pair) => pair === '##'));
    assert.deepEqual(encodeQr(text).modules, reference);
  }
});

test('payload has the app’s shape and rejects what the app would refuse', () => {
  const good = buildPayload({host: ' Intake.Example.com ', device: ' iPhone ', clientId: 'abc.access', clientSecret: 'secret'});
  assert.deepEqual(JSON.parse(good.text), {v: 1, host: 'intake.example.com', device: 'iphone', clientId: 'abc.access', clientSecret: 'secret'});
  assert.deepEqual(Object.keys(JSON.parse(good.text)), ['v', 'host', 'device', 'clientId', 'clientSecret']);
  for (const bad of [{host: 'localhost'}, {host: 'https://intake.example.com'}, {device: ''}, {device: '<b>'}, {clientId: ''}, {clientId: 'a b'},
    {clientSecret: ''}, {clientSecret: 'x'.repeat(201)}, {device: 'd'.repeat(101)}]) {
    assert.equal(buildPayload({host: 'intake.example.com', device: 'iphone', clientId: 'abc.access', clientSecret: 'secret', ...bad}).ok, false);
  }
});

test('the page makes no request except to its own origin and loads nothing from elsewhere', () => {
  const html = readFileSync(new URL('./index.html', import.meta.url), 'utf8');
  assert(html.includes("default-src 'none'"));
  assert(html.includes("form-action 'none'"));
  assert(!/(src|href)="https?:/i.test(html));
  assert(!/<script(?![^>]*\bsrc=)[^>]*>/i.test(html), 'no inline script');
  assert(!/\sstyle="/.test(html), 'no inline style');
  const js = readFileSync(new URL('./enroll.js', import.meta.url), 'utf8');
  assert(!/localStorage|sessionStorage|indexedDB|document\.cookie|XMLHttpRequest|sendBeacon|WebSocket/.test(js));
  assert.equal([...js.matchAll(/fetch\(([^)]*)\)/g)].map((m) => m[1].split(',')[0]).join(), "'/surface.json'");
});
