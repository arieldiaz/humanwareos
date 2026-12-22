// Settings: where the dashboard's numbers come from. One row for each source: whether it is connected,
// and the latest data the log holds from it. The home says none of this.
import {el, monthDay, clock, startFeed, mountTabs} from '/dashboard/shared.js';

const root = document.getElementById('dashboard');
const name = (source) => (source.importer ? source.importer[0].toUpperCase() + source.importer.slice(1) : null);

// Whether data arrives, in a few words. An importer is named; a source logged by hand has none.
function state(source) {
  const importer = name(source);
  switch (source.state) {
    case 'live': return importer ? `${importer} connected` : 'Connected';
    case 'waiting': return importer ? `${importer} connected, no data yet` : 'No data yet';
    case 'not_connected': return importer ? `${importer} not connected` : 'Not connected';
    case 'empty': return 'No source yet';
    default: return source.state;
  }
}

function render(data) {
  root.replaceChildren(el('table', {class: 'd-sources'},
    el('thead', {}, el('tr', {}, el('th', {scope: 'col'}, 'Source'), el('th', {scope: 'col'}, 'Status'), el('th', {scope: 'col'}, 'Last data'))),
    el('tbody', {}, (data.sources ?? []).map((source) => el('tr', {'data-state': source.state},
      el('th', {scope: 'row'}, source.label),
      el('td', {}, state(source)),
      el('td', {}, source.lastAt ? `${monthDay(source.lastAt.slice(0, 10))}, ${clock(source.lastAt)}` : '–'))))));
}

startFeed(root, document.getElementById('status'), render);
mountTabs(null);
