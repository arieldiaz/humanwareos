import {pairingLink, revokeQuestion, rows} from './view.js';

// Served by the capture service's private listener; every request is relative to this page.
const $ = (id) => document.getElementById(id);
const list = $('list');
const add = $('add');
const message = $('message');
let known = new Set();
let watch = null;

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
    add.disabled = !pairing;
    if (!pairing) say('Pairing is not configured on this installation: the capture service has no captureOrigin.', true);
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

add.addEventListener('click', async () => {
  add.disabled = true;
  say('');
  try {
    const response = await post('ticket', {});
    const body = await response.json().catch(() => ({}));
    if (!response.ok) throw new Error(body.error ?? `HTTP ${response.status}`);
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

// Refreshes the list until a new device appears or the ticket expires.
function watchFor(until) {
  clearInterval(watch);
  watch = setInterval(async () => {
    const devices = await load();
    const paired = devices?.find((device) => !known.has(device.id));
    if (paired || Date.now() > until) {
      clearInterval(watch);
      if (paired) say(`${paired.name} is paired.`);
    }
  }, 3000);
}

load();
