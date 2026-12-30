// What the dashboard's pages share: small drawing helpers and the loop that loads
// /dashboard/data.json (built by ops/dashboard/dashboard.py) and says how fresh it is.
// Every sum arrives computed; the pages only scale and place.
const DATA_URL = '/dashboard/data.json';
const REFRESH_MS = 60_000;
const STALE_MS = 20 * 60_000;
// Bottom of a stack first.
export const MACROS = [['proteinG', 'Protein'], ['carbsG', 'Carbs'], ['fatG', 'Fat'], ['alcoholG', 'Alcohol']];

export function el(tag, attrs = {}, ...kids) {
  const node = document.createElement(tag);
  for (const [key, value] of Object.entries(attrs)) {
    if (value === null || value === undefined || value === false) continue;
    if (key === 'class') node.className = value;
    else if (key === 'style') node.style.cssText = value;
    else node.setAttribute(key, value === true ? '' : value);
  }
  node.append(...kids.flat().filter((kid) => kid !== null && kid !== undefined && kid !== false));
  return node;
}

export const whole = (value) => Math.round(value).toLocaleString('en-US');
export const signed = (value) => `${value > 0 ? '+' : value < 0 ? '−' : ''}${whole(Math.abs(value))}`;
export const date = (day) => new Date(`${day}T12:00:00Z`);
export const weekday = (day) => date(day).toLocaleDateString('en-US', {weekday: 'short', timeZone: 'UTC'}).slice(0, 2);
export const monthDay = (day) => date(day).toLocaleDateString('en-US', {month: 'short', day: 'numeric', timeZone: 'UTC'});
export const longDay = (day) => date(day).toLocaleDateString('en-US', {weekday: 'long', month: 'long', day: 'numeric', timeZone: 'UTC'});
export const pct = (value, top) => `${Math.max(0, Math.min(100, (value / top) * 100)).toFixed(2)}%`;
export function clock(stamp) {
  const hour = Number(stamp.slice(11, 13));
  return `${hour % 12 || 12}:${stamp.slice(14, 16)} ${hour < 12 ? 'AM' : 'PM'}`;
}

// An axis with four or five round gridlines.
export function ticksFor(top) {
  const step = [10, 25, 50, 100, 250, 500, 1000, 2000].find((size) => top / size <= 5) || 2500;
  const ticks = [];
  for (let value = 0; value <= top; value += step) ticks.push(value);
  return ticks;
}

export const gridlines = (top) => ticksFor(top).map((tick) => el('div', {class: 'd-grid', style: `bottom:${pct(tick, top)}`}, el('span', {}, whole(tick))));

// A bar's segments: the calories each macro supplies, protein at the bottom. `label` may put text on a segment.
export function segments(energy, label = () => null) {
  return MACROS.map(([key]) => (energy?.[key] ? el('i', {class: `d-m-${key}`, style: `flex-grow:${energy[key]}`}, label(key)) : null));
}

// The bottom menu of the dashboard's app pages, the same three as the Helm app: Home, Helm (the private
// domain's own home) and Actions. `current` names the page it is on, or null for a page that is none of them.
const TABS = [
  ['home', 'Home', '/dashboard/', '<path d="M4 11l8-7 8 7v9h-5v-6H9v6H4z"/>'],
  ['helm', 'Helm', '/', '<path d="M12 3v14M12 4c4 3 6 7 6.5 11H12M10.5 7C8.5 9.5 7 12 6.5 15h4M3.5 18h17l-2 3h-13z"/>'],
  ['actions', 'Actions', '/dashboard/actions/', '<rect x="4" y="4" width="6.5" height="6.5" rx="1.5"/><rect x="13.5" y="4" width="6.5" height="6.5" rx="1.5"/><rect x="4" y="13.5" width="6.5" height="6.5" rx="1.5"/><rect x="13.5" y="13.5" width="6.5" height="6.5" rx="1.5"/>'],
];

export function mountTabs(current) {
  const nav = el('nav', {class: 'd-tabs', 'aria-label': 'Sections'}, TABS.map(([id, label, href, icon]) => {
    const link = el('a', {href, 'aria-current': id === current ? 'page' : null});
    link.innerHTML = `<svg viewBox="0 0 24 24" aria-hidden="true">${icon}</svg>`;
    link.append(label);
    return link;
  }));
  document.body.append(nav);
}

// Loads the data now, every minute, and when the page comes back into view; calls `render(data)` on each
// good load, and keeps the status line honest: current, stale, or unavailable.
export function startFeed(root, status, render, url = DATA_URL) {
  let data = null;
  const report = (problem) => {
    if (problem) {
      status.textContent = data ? `Showing the last copy. ${problem}` : problem;
      status.dataset.state = 'unavailable';
      return;
    }
    const age = Date.now() - new Date(data.generatedAt).getTime();
    const stale = age > STALE_MS;
    status.textContent = `${stale ? 'Stale: last built' : 'Updated'} ${age > 86_400_000 ? `${monthDay(data.generatedAt.slice(0, 10))}, ` : ''}${clock(data.generatedAt)}`
      + (data.unreadableLines ? ` · ${data.unreadableLines} unreadable log line${data.unreadableLines === 1 ? '' : 's'}` : '');
    status.dataset.state = stale || data.unreadableLines ? 'stale' : 'current';
  };
  const load = async () => {
    try {
      const response = await fetch(url, {cache: 'no-store'});
      if (!response.ok) throw new Error(`The data file answered ${response.status}.`);
      const next = await response.json();
      if (next.schemaVersion !== 1) throw new Error(`Unknown data version ${next.schemaVersion}.`);
      data = next;
      render(data);
      report(null);
    } catch (error) {
      if (!data) root.replaceChildren(el('p', {class: 'd-empty'}, 'The dashboard has no data to show.'));
      report(`Data unavailable: ${error.message}`);
    }
  };
  document.addEventListener('visibilitychange', () => { if (!document.hidden) load(); });
  setInterval(load, REFRESH_MS);
  load();
}
