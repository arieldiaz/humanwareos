// Settings: the integrations. One row each for Apple Health, the apps and devices that write through it
// (Oura, Apple Watch, Withings, OMRON and any other found in the log), with whether data arrives, what it
// supplies and the latest of it. The home says none of this.
import {el, monthDay, clock, startFeed, mountTabs} from '/dashboard/shared.js';

const root = document.getElementById('dashboard');

// Whether data arrives, in a few words.
function status(row) {
  switch (row.state) {
    case 'connected': return 'Connected';
    case 'not_connected': return 'Not connected. Connect it in the Helm app, under Settings.';
    case 'live': return row.through ? `Connected through ${row.through}` : 'Connected';
    case 'no_data': return row.through ? `No data in ${row.through} yet` : 'No data yet';
    default: return row.state;
  }
}

// Withings is connected on its own page until its data arrives directly rather than through Apple Health.
const connectLink = (row) => row.id === 'withings' && row.through && [' ', el('a', {href: '/withings/'}, 'Connect Withings')];

const when = (stamp) => (stamp ? `${monthDay(stamp.slice(0, 10))}, ${clock(stamp)}` : '\u2013');
const sentence = (words) => { const text = words.join(', '); return text ? text[0].toUpperCase() + text.slice(1) : '\u2013'; };

function render(data) {
  root.replaceChildren(el('table', {class: 'd-integrations'},
    el('thead', {}, el('tr', {}, el('th', {scope: 'col'}, 'Integration'), el('th', {scope: 'col'}, 'Status'),
      el('th', {scope: 'col'}, 'Supplies'), el('th', {scope: 'col'}, 'Latest'))),
    el('tbody', {}, (data.integrations ?? []).map((row) => el('tr', {'data-state': row.state},
      el('th', {scope: 'row'}, row.name),
      el('td', {}, status(row), connectLink(row)),
      // What it is for, until its data arrives.
      el('td', {}, sentence(row.supplies ?? [])),
      el('td', {}, when(row.lastAt)))))));
}

startFeed(root, document.getElementById('status'), render);
mountTabs(null);
