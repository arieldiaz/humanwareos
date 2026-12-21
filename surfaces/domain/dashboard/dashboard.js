// The private dashboard: one chart. The current week, a stack of calories by macro for each day with
// protein at the bottom, so the protein segment reads against a thin red line at the protein target; and
// under each bar, the day's numbers. Draws /dashboard/data.json, which ops/dashboard/dashboard.py builds
// from the health log. Every sum arrives computed; this file only scales and places.
const DATA_URL = '/dashboard/data.json';
const REFRESH_MS = 60_000;
const STALE_MS = 20 * 60_000;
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
const date = (day) => new Date(`${day}T12:00:00Z`);
const weekday = (day) => date(day).toLocaleDateString('en-US', {weekday: 'short', timeZone: 'UTC'}).slice(0, 2);
const monthDay = (day) => date(day).toLocaleDateString('en-US', {month: 'short', day: 'numeric', timeZone: 'UTC'});
const pct = (value, top) => `${Math.max(0, Math.min(100, (value / top) * 100)).toFixed(2)}%`;
function clock(stamp) {
  const hour = Number(stamp.slice(11, 13));
  return `${hour % 12 || 12}:${stamp.slice(14, 16)} ${hour < 12 ? 'AM' : 'PM'}`;
}

// Bottom of the stack first.
const MACROS = [['proteinG', 'Protein'], ['carbsG', 'Carbs'], ['fatG', 'Fat'], ['alcoholG', 'Alcohol']];

// A calorie axis with four or five round gridlines.
function ticksFor(top) {
  const step = [100, 250, 500, 1000, 2000].find((size) => top / size <= 5) || 2500;
  const ticks = [];
  for (let value = 0; value <= top; value += step) ticks.push(value);
  return ticks;
}

function weekChart() {
  const days = data.days.slice(-7);
  const week = data.weeks.find((entry) => entry.current);
  // A day's stack: the calories each macro supplies. No food log, or a feed older than the page, is no stack.
  const stacks = days.map((day) => (day.food.count && day.food.energy ? MACROS.map(([key]) => day.food.energy[key] ?? 0) : null));
  const heights = stacks.map((stack) => (stack ? stack.reduce((sum, value) => sum + value, 0) : null));
  const target = days.findLast((day) => day.targetEnergy?.proteinG);
  const firstTarget = days.findIndex((day) => day.targetEnergy?.proteinG);
  const burns = days.map((day) => day.burn?.totalCalories ?? null);
  const top = Math.max(800, ...heights.filter((value) => value !== null), target?.targetEnergy.proteinG ?? 0,
    ...burns.filter((value) => value !== null)) * 1.12;
  const shown = MACROS.filter((_, index) => index < 3 || stacks.some((stack) => stack && stack[index] > 0));

  const plot = el('div', {class: 'd-plot'},
    ticksFor(top).map((tick) => el('div', {class: 'd-grid', style: `bottom:${pct(tick, top)}`}, el('span', {}, whole(tick)))),
    el('div', {class: 'd-cols'}, days.map((day, index) => el('div', {class: `d-col ${day.day === data.today ? 'd-today' : ''}`},
      stacks[index]
        ? el('div', {class: 'd-stack', style: `height:${pct(heights[index], top)}`},
          stacks[index].map((value, i) => (value ? el('i', {class: `d-m-${MACROS[i][0]}`, style: `flex-grow:${value}`}) : null)))
        : day.future ? null : el('i', {class: 'd-stub'}),
      burns[index] ? el('i', {class: 'd-burn', style: `bottom:${pct(burns[index], top)}`}) : null))),
    target ? el('div', {class: 'd-target', style: `bottom:${pct(target.targetEnergy.proteinG, top)};left:${(Math.max(firstTarget, 0) / days.length * 100).toFixed(2)}%`},
      el('span', {}, `protein target ${whole(target.targets.proteinG)} g`)) : null);

  const cell = (day, index, value) => el('td', {class: day.day === data.today ? 'd-today' : ''},
    day.future ? '' : stacks[index] ? value : '–');
  const row = (label, swatch, value, cls) => el('tr', {class: cls},
    el('th', {scope: 'row'}, swatch ? el('i', {class: swatch}) : null, label), days.map((day, index) => cell(day, index, value(day))));
  const table = el('table', {class: 'd-rows'},
    el('thead', {}, el('tr', {}, el('td', {}), days.map((day) => el('th', {scope: 'col', class: day.day === data.today ? 'd-today' : ''},
      `${weekday(day.day)} ${Number(day.day.slice(8))}`)))),
    el('tbody', {},
      row('kcal', null, (day) => whole(day.food.totals.kcal ?? 0), 'd-total'),
      shown.map(([key, label]) => row(`${label} g`, `d-m-${key}`, (day) => whole(day.food.totals[key] ?? 0))),
      burns.some((value) => value !== null)
        ? el('tr', {}, el('th', {scope: 'row'}, el('i', {class: 'd-key-burn'}), 'Burned'),
          days.map((day, index) => el('td', {class: day.day === data.today ? 'd-today' : ''}, burns[index] ? whole(burns[index]) : day.future ? '' : '–')))
        : null));

  const said = days.filter((day) => !day.future).map((day, i) => (stacks[i]
    ? `${monthDay(day.day)}: ${whole(day.food.totals.kcal)} calories, protein ${whole(day.food.totals.proteinG)} grams`
    : `${monthDay(day.day)}: nothing logged`)).join('. ');
  const burnSource = data.sources.find((source) => source.id === 'burn');
  return el('figure', {class: 'd-week'},
    el('figcaption', {}, el('b', {}, `Week ${week.number}`), ` ${monthDay(days[0].day)} to ${monthDay(days[6].day)}`,
      el('span', {}, 'calories by macro')),
    el('div', {role: 'img', 'aria-label': `Calories by macro for each day of the week. ${said}.${target ? ` Red line: protein target ${whole(target.targets.proteinG)} grams.` : ''}`}, plot),
    table,
    el('p', {class: 'd-note'},
      target ? `A gram of protein is 4 kcal, so the red line sits at ${whole(target.targetEnergy.proteinG)} kcal: the protein segment reaches it at ${whole(target.targets.proteinG)} g.` : null,
      burnSource && burnSource.state !== 'live' ? ' Calories burned join the chart when a source supplies them.' : null));
}

function render() {
  if (data) root.replaceChildren(weekChart());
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

document.addEventListener('visibilitychange', () => { if (!document.hidden) load(); });
setInterval(load, REFRESH_MS);
load();
