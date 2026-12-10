import {encodeQr, drawQr} from './qr.js';
import {buildPayload} from './payload.js';

const SHOW_SECONDS = 90;
const $ = (id) => document.getElementById(id);
const form = $('form');
const result = $('result');
const canvas = $('code');
const message = $('message');
const countdown = $('countdown');
let timer = null;

// Hides the code. Clearing the form too leaves nothing on the page to scan or copy.
const hide = (note = '') => {
  clearInterval(timer);
  timer = null;
  result.hidden = true;
  canvas.width = canvas.height = 0;
  $('text').value = '';
  message.textContent = note;
};
const clear = (note = '') => {
  hide(note);
  $('clientSecret').value = '';
};

fetch('/surface.json', {cache: 'no-store'})
  .then((response) => (response.ok ? response.json() : {}))
  .then((surface) => { if (surface.captureHost && !$('host').value) $('host').value = surface.captureHost; })
  .catch(() => {});

form.addEventListener('submit', (event) => {
  event.preventDefault();
  hide();
  const built = buildPayload({host: $('host').value, device: $('device').value, clientId: $('clientId').value, clientSecret: $('clientSecret').value});
  if (!built.ok) { message.textContent = built.error; return; }
  drawQr(canvas, encodeQr(built.text), 6);
  $('text').value = built.text;
  result.hidden = false;
  let left = SHOW_SECONDS;
  countdown.textContent = `${left}s`;
  timer = setInterval(() => {
    left -= 1;
    if (left <= 0) clear('Cleared. Enter the token again to show another code.');
    else countdown.textContent = `${left}s`;
  }, 1000);
});

$('clear').addEventListener('click', () => clear('Cleared.'));
$('copy').addEventListener('click', async () => {
  try { await navigator.clipboard.writeText($('text').value); message.textContent = 'Code text copied. Paste it into the app, then clear your clipboard.'; }
  catch { $('text').select(); message.textContent = 'Select and copy the code text.'; }
});
window.addEventListener('pagehide', () => clear());
