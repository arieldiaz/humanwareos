import {PHONE_SCHEME, pairingLink, revokeQuestion, rows, timeLeft} from './view.js';
import {drawQr, encodeQr} from './qr.js';

// Served by the capture service's private listener; every request is relative to this page.
const $ = (id) => document.getElementById(id);
const list = $('list');
const add = $('add');
const addPhone = $('add-phone');
const phone = $('phone');
const code = $('phone-code');
const message = $('message');
let known = new Set();
let watch = null;
let countdown = null;
let phoneLink = '';

const say = (text, problem = false) => { message.textContent = text; message.classList.toggle('problem', problem); };
const post = (path, body) => fetch(path, {method: 'POST', headers: {'content-type': 'application/json'}, body: JSON.stringify(body), cache: 'no-store'});

function render(devices) {
  list.replaceChildren(...rows(devices).map((row) => {
    const item = document.createElement('article');
    item.className = row.revoked ? 'device revoked' : 'device';
    const text = document.createElement('div');
    const name = document.createElement('div');
    name.className = 'name';
    name.textContent = row.name;
    const meta = document.createElement('div');
    meta.className = 'meta';
    meta.textContent = row.revoked ? `${row.detail} · ${row.revoked}` : row.detail;
    text.append(name, meta);
    item.append(text);
    if (!row.revoked) {
      const revoke = document.createElement('button');
      revoke.type = 'button';
      revoke.textContent = 'Revoke';
      revoke.addEventListener('click', () => revokeDevice(row));
      item.append(revoke);
    }
    return item;
  }));
  if (!devices.length) {
    const empty = document.createElement('p');
    empty.className = 'empty';
    empty.textContent = 'No devices are paired yet.';
    list.append(empty);
  }
}

async function load() {
  try {
    const response = await fetch('list', {cache: 'no-store'});
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    const {devices, pairing} = await response.json();
    render(devices);
    add.disabled = addPhone.disabled = !pairing;
    if (!pairing) say('Pairing is not configured on this installation: the capture service cannot announce it.', true);
    list.setAttribute('aria-busy', 'false');
    return devices;
  } catch (error) {
    list.setAttribute('aria-busy', 'false');
    say(`Device list unavailable: ${error.message}`, true);
    return null;
  }
}

async function revokeDevice(row) {
  if (!window.confirm(revokeQuestion(row.name))) return;
  const response = await post('revoke', {id: row.id}).catch(() => null);
  if (response?.ok) say(`${row.name} is revoked.`);
  else say(`${row.name} could not be revoked${response ? ` (HTTP ${response.status})` : ''}.`, true);
  await load();
}

// A one-time ticket from the service. The page that mints it is the only one that can.
async function mint() {
  const response = await post('ticket', {});
  const body = await response.json().catch(() => ({}));
  if (!response.ok) throw new Error(body.error ?? `HTTP ${response.status}`);
  return body;
}

add.addEventListener('click', async () => {
  add.disabled = true;
  say('');
  hidePhone();
  try {
    const body = await mint();
    const link = pairingLink(new URL('pair', location.href).href, body.ticket, body.captureUrl);
    if (!link) throw new Error('this page is not served over https');
    say('Confirm in Helm. This list shows the Mac once it is paired, and a notice of the pairing is posted to Slack. If nothing opened, install Helm and try again.');
    known = new Set(((await load()) ?? []).map((device) => device.id));
    location.href = link;
    watchFor(Date.parse(body.expiresAt));
  } catch (error) {
    say(`Could not start pairing: ${error.message}`, true);
    add.disabled = false;
  }
});

// The phone's code is drawn here and nowhere else: it is cleared when it expires, is used, is hidden or the page is left.
function hidePhone() {
  clearInterval(countdown);
  phone.hidden = true;
  code.width = code.height = 0;
  phoneLink = '';
}

addPhone.addEventListener('click', async () => {
  addPhone.disabled = true;
  say('');
  hidePhone();
  try {
    const body = await mint();
    const link = pairingLink(new URL('pair', location.href).href, body.ticket, body.captureUrl, PHONE_SCHEME);
    if (!link) throw new Error('this page is not served over https');
    const until = Date.parse(body.expiresAt);
    known = new Set(((await load()) ?? []).map((device) => device.id));
    drawQr(code, encodeQr(link), 5);
    phoneLink = link;
    phone.hidden = false;
    const tick = () => {
      const left = timeLeft(until);
      if (left) { $('phone-left').textContent = `Scan this in the HumanwareOS app, under Settings, Private network, Pair. The code works once and expires in ${left}.`; return; }
      hidePhone();
      say('That code expired. Click Add a phone or tablet for a new one.');
    };
    tick();
    countdown = setInterval(tick, 1000);
    watchFor(until);
  } catch (error) {
    say(`Could not start pairing: ${error.message}`, true);
    addPhone.disabled = false;
  }
});

$('phone-clear').addEventListener('click', () => { hidePhone(); say('The code is hidden. It stays valid until it expires.'); });
$('phone-copy').addEventListener('click', async () => {
  try { await navigator.clipboard.writeText(phoneLink); say('Link copied. Paste it into the app, then clear your clipboard.'); }
  catch { say('The link could not be copied. Scan the code instead.', true); }
});
window.addEventListener('pagehide', hidePhone);

// Refreshes the list until a new device appears or the ticket expires.
function watchFor(until) {
  clearInterval(watch);
  watch = setInterval(async () => {
    const devices = await load();
    const paired = devices?.find((device) => !known.has(device.id));
    if (paired || Date.now() > until) {
      clearInterval(watch);
      if (paired) { hidePhone(); say(`${paired.name} is paired.`); }
    }
  }, 3000);
}

load();
