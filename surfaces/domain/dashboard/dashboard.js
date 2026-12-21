// The private dashboard, laid out as a home screen: the day, two charts of the current week, and the
// four primary actions. One chart is protein in grams against a thin red line at the target. The other
// is total calories, stacked by macro with protein at the bottom, against a dotted line at what each day
// burned, with the difference underneath. Draws /dashboard/data.json, which ops/dashboard/dashboard.py
// builds from the health log. Every sum arrives computed; this file only scales and places.
const DATA_URL = '/dashboard/data.json';
const REFRESH_MS = 60_000;
const STALE_MS = 20 * 60_000;
const PALETTES = [['helm', 'Helm'], ['bright', 'Bright'], ['deep', 'Deep']];
const root = document.getElementById('dashboard');
const status = document.getElementById('status');
let data = null;

function el(tag, attrs = {}, ...kids) {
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

const whole = (value) => Math.round(value).toLocaleString('en-US');
const signed = (value) => `${value > 0 ? '+' : value < 0 ? '−' : ''}${whole(Math.abs(value))}`;
const date = (day) => new Date(`${day}T12:00:00Z`);
const weekday = (day) => date(day).toLocaleDateString('en-US', {weekday: 'short', timeZone: 'UTC'}).slice(0, 2);
const monthDay = (day) => date(day).toLocaleDateString('en-US', {month: 'short', day: 'numeric', timeZone: 'UTC'});
const longDay = (day) => date(day).toLocaleDateString('en-US', {weekday: 'long', month: 'long', day: 'numeric', timeZone: 'UTC'});
const pct = (value, top) => `${Math.max(0, Math.min(100, (value / top) * 100)).toFixed(2)}%`;
function clock(stamp) {
  const hour = Number(stamp.slice(11, 13));
  return `${hour % 12 || 12}:${stamp.slice(14, 16)} ${hour < 12 ? 'AM' : 'PM'}`;
}

// Bottom of the stack first.
const MACROS = [['proteinG', 'Protein'], ['carbsG', 'Carbs'], ['fatG', 'Fat'], ['alcoholG', 'Alcohol']];

// An axis with four or five round gridlines.
function ticksFor(top) {
  const step = [10, 25, 50, 100, 250, 500, 1000, 2000].find((size) => top / size <= 5) || 2500;
  const ticks = [];
  for (let value = 0; value <= top; value += step) ticks.push(value);
  return ticks;
}

const isToday = (day) => (day.day === data.today ? 'd-today' : '');

// The shared frame of a chart: gridlines with axis labels, a column per day, and the day names underneath.
function plot({days, top, columns, overlay}) {
  return [
    el('div', {class: 'd-plot'},
      ticksFor(top).map((tick) => el('div', {class: 'd-grid', style: `bottom:${pct(tick, top)}`}, el('span', {}, whole(tick)))),
      el('div', {class: 'd-cols'}, days.map((day, index) => el('div', {class: `d-col ${isToday(day)}`}, columns(day, index)))),
      overlay),
    el('div', {class: 'd-x', 'aria-hidden': 'true'}, days.map((day) => el('span', {class: isToday(day)}, `${weekday(day.day)} ${Number(day.day.slice(8))}`))),
  ];
}

// Rows of numbers under a chart, one column under each bar. The row names carry the swatches, so they are the legend.
function rows(days, list) {
  return el('table', {class: 'd-rows'}, el('tbody', {}, list.map(([label, swatch, value]) => el('tr', {},
    el('th', {scope: 'row'}, swatch ? el('i', {class: swatch}) : null, label),
    days.map((day) => el('td', {class: isToday(day)}, day.future ? '' : value(day) ?? '–'))))));
}

function proteinChart(days) {
  const grams = days.map((day) => (day.food.count ? day.food.totals.proteinG ?? 0 : null));
  const target = days.findLast((day) => day.targets?.proteinG)?.targets.proteinG;
  const firstTarget = days.findIndex((day) => day.targets?.proteinG);
  const top = Math.max(100, ...grams.filter((value) => value !== null), target ?? 0) * 1.15;
  const said = days.filter((day) => !day.future).map((day, i) => `${monthDay(day.day)}: ${grams[i] === null ? 'nothing logged' : `${whole(grams[i])} grams`}`).join('. ');
  return el('figure', {class: 'd-chart'},
    el('figcaption', {}, el('b', {}, 'Protein'), ' grams a day'),
    el('div', {role: 'img', 'aria-label': `Protein per day. ${said}.${target ? ` Red line: target ${whole(target)} grams.` : ''}`},
      plot({days, top,
        columns: (day, index) => (grams[index] === null ? (day.future ? null : el('i', {class: 'd-stub'})) : [
          el('span', {class: 'd-value'}, whole(grams[index])),
          el('i', {class: 'd-bar d-m-proteinG', style: `height:${pct(grams[index], top)}`})]),
        overlay: target ? el('div', {class: 'd-target', style: `bottom:${pct(target, top)};left:${(Math.max(firstTarget, 0) / days.length * 100).toFixed(2)}%`},
          el('span', {}, `target ${whole(target)} g`)) : null})),
    rows(days, [['To go', null, (day) => {
      if (!day.food.count || !day.targets?.proteinG) return null;
      const left = day.targets.proteinG - (day.food.totals.proteinG ?? 0);
      return left > 0 ? whole(left) : '✓';
    }]]));
}

function caloriesChart(days) {
  // A bar is the calories as logged; its segments split that height by the calories each macro supplies.
  const kcal = days.map((day) => (day.food.count ? day.food.totals.kcal ?? 0 : null));
  const burned = days.map((day) => day.burn?.totalCalories ?? null);
  const top = Math.max(800, ...kcal.filter((value) => value !== null), ...burned.filter((value) => value !== null)) * 1.12;
  const shown = MACROS.filter(([key], index) => index < 3 || days.some((day) => day.food.count && day.food.energy?.[key] > 0));
  const said = days.filter((day) => !day.future).map((day, i) => `${monthDay(day.day)}: ${kcal[i] === null ? 'nothing logged' : `${whole(kcal[i])} calories`}${burned[i] ? `, burned ${whole(burned[i])}` : ''}`).join('. ');
  const burnSource = data.sources.find((source) => source.id === 'burn');
  return el('figure', {class: 'd-chart'},
    el('figcaption', {}, el('b', {}, 'Calories'), ' by macro, against burned'),
    el('div', {role: 'img', 'aria-label': `Calories per day, stacked by macro. ${said}. Dotted line: calories burned.`},
      plot({days, top,
        columns: (day, index) => [
          ...(kcal[index] === null ? (day.future ? [] : [el('i', {class: 'd-stub'})]) : [
            el('span', {class: 'd-value'}, whole(kcal[index])),
            el('div', {class: 'd-bar d-stack', style: `height:${pct(kcal[index], top)}`},
              MACROS.map(([key]) => (day.food.energy?.[key] ? el('i', {class: `d-m-${key}`, style: `flex-grow:${day.food.energy[key]}`}) : null)))]),
          burned[index] ? el('i', {class: 'd-burn', style: `bottom:${pct(burned[index], top)}`}) : null],
        overlay: null})),
    rows(days, [
      ...shown.map(([key, label]) => [`${label} g`, `d-m-${key}`, (day) => (day.food.count ? whole(day.food.totals[key] ?? 0) : null)]),
      ['Burned', 'd-key-burn', (day) => (day.burn?.totalCalories ? whole(day.burn.totalCalories) : null)],
      ['Delta', null, (day) => (day.food.count && day.burn?.totalCalories ? signed((day.food.totals.kcal ?? 0) - day.burn.totalCalories) : null)],
    ]),
    burnSource && burnSource.state !== 'live'
      ? el('p', {class: 'd-note'}, 'Burned and delta fill in when a source supplies calories burned. Delta is eaten minus burned.') : null);
}

// The day: the date, and where today stands on the two numbers the charts track.
function dayHeader(today, week) {
  const totals = today.food.totals;
  const target = today.targets?.proteinG;
  const left = target ? target - (totals.proteinG ?? 0) : null;
  const burned = today.burn?.totalCalories;
  const start = data.trackingStart;
  const count = start && data.today >= start ? Math.round((date(data.today) - date(start)) / 86_400_000) + 1 : null;
  return el('header', {class: 'd-day'},
    el('div', {}, el('h2', {}, longDay(data.today)),
      el('p', {}, [`Week ${week.number}`, count ? `day ${count} of tracking` : null].filter(Boolean).join(' · '))),
    el('dl', {class: 'd-now'},
      el('div', {}, el('dt', {}, 'Protein today'),
        el('dd', {}, el('b', {}, whole(totals.proteinG ?? 0)), target ? ` / ${whole(target)} g` : ' g'),
        left === null ? null : el('dd', {class: 'd-sub'}, left > 0 ? `${whole(left)} g to go` : `${whole(-left)} g over`)),
      el('div', {}, el('dt', {}, 'Calories today'),
        el('dd', {}, el('b', {}, whole(totals.kcal ?? 0)), ' kcal'),
        el('dd', {class: 'd-sub'}, burned ? `burned ${whole(burned)} · delta ${signed((totals.kcal ?? 0) - burned)}` : 'burned: no data yet'))));
}

// Temporary: three orange, blue and green palettes to choose from. Remove once one is chosen.
function palettePicker() {
  const current = document.documentElement.dataset.palette;
  return el('div', {class: 'd-palettes', role: 'group', 'aria-label': 'Color palette'}, el('span', {}, 'Colors'),
    PALETTES.map(([id, label], index) => {
      const button = el('button', {type: 'button', 'aria-pressed': id === current ? 'true' : 'false', 'data-palette': id},
        el('i', {class: 'd-m-proteinG'}), el('i', {class: 'd-m-carbsG'}), el('i', {class: 'd-m-fatG'}), `${index + 1} ${label}`);
      button.addEventListener('click', () => {
        document.documentElement.dataset.palette = id;
        try { localStorage.setItem('dashboard.palette', id); } catch { /* private mode: the choice lasts for this visit */ }
        render();
      });
      return button;
    }));
}

function render() {
  if (!data) return;
  const days = data.days.slice(-7);
  const today = data.days.find((day) => day.day === data.today);
  const week = data.weeks.find((entry) => entry.current);
  root.replaceChildren(dayHeader(today, week),
    el('div', {class: 'd-charts'}, proteinChart(days), caloriesChart(days)),
    palettePicker());
}

function report(problem) {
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
}

async function load() {
  try {
    const response = await fetch(DATA_URL, {cache: 'no-store'});
    if (!response.ok) throw new Error(`The data file answered ${response.status}.`);
    const next = await response.json();
    if (next.schemaVersion !== 1) throw new Error(`Unknown data version ${next.schemaVersion}.`);
    data = next;
    render();
    report(null);
  } catch (error) {
    if (!data) root.replaceChildren(el('p', {class: 'd-empty'}, 'The dashboard has no data to show.'));
    report(`Data unavailable: ${error.message}`);
  }
}

let saved = null;
try { saved = localStorage.getItem('dashboard.palette'); } catch { /* no storage */ }
document.documentElement.dataset.palette = PALETTES.some(([id]) => id === saved) ? saved : PALETTES[0][0];

// The four primary actions. This page cannot capture yet, and says so instead of doing nothing.
const said = document.getElementById('action-note');
document.querySelectorAll('.d-actions button').forEach((button) => button.addEventListener('click', () => {
  said.textContent = `${button.dataset.action} from this page is not connected yet. Use the Helm app.`;
}));

document.addEventListener('visibilitychange', () => { if (!document.hidden) load(); });
setInterval(load, REFRESH_MS);
load();
