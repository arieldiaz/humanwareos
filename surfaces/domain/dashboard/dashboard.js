// The dashboard's home: the week's number, one chart, the macros in grams under it, and the four
// primary actions. The chart's axis is calories, fixed at 2,000 until a day or its burn goes higher: each
// day is the calories as logged, stacked by macro with protein at the bottom and the day's protein in
// grams written on that segment. A thin red line is the protein target (its grams at 4 kcal each),
// and a dotted dark line what a day burned, so the gap above a bar is the deficit.
import {MACROS, el, whole, signed, monthDay, pct, gridlines, segments, startFeed} from '/dashboard/shared.js';

const AXIS_TOP = 2000;
const root = document.getElementById('dashboard');
const heading = document.getElementById('week');
let data = null;

const isToday = (day) => (day.day === data.today ? 'd-today' : '');
// M T W T F S S: the week runs Monday to Sunday, so the place says which T and which S.
const letter = (day) => new Date(`${day}T12:00:00Z`).toLocaleDateString('en-US', {weekday: 'narrow', timeZone: 'UTC'});

// Rows of numbers under the chart, one column under each bar. The row names carry the swatches, so they are the legend.
function rows(days, list) {
  return el('table', {class: 'd-rows'}, el('tbody', {}, list.map(([label, swatch, value]) => el('tr', {},
    el('th', {scope: 'row'}, swatch ? el('i', {class: swatch}) : null, label),
    days.map((day) => el('td', {class: isToday(day)}, day.future ? '' : value(day) ?? '–'))))));
}

function weekChart(days) {
  // A bar is the calories as logged; its segments split that height by the calories each macro supplies.
  const kcal = days.map((day) => (day.food.count ? day.food.totals.kcal ?? 0 : null));
  const burned = days.map((day) => day.burn?.totalCalories ?? null);
  const target = days.findLast((day) => day.targetEnergy?.proteinG);
  const firstTarget = days.findIndex((day) => day.targetEnergy?.proteinG);
  const highest = Math.max(0, ...kcal.filter((value) => value !== null), ...burned.filter((value) => value !== null));
  const top = highest > AXIS_TOP ? Math.ceil((highest * 1.05) / 500) * 500 : AXIS_TOP;
  const shown = MACROS.filter(([key], index) => index < 3 || days.some((day) => day.food.count && day.food.energy?.[key] > 0));
  const anyBurn = burned.some((value) => value !== null);
  const said = days.filter((day) => !day.future).map((day, i) => `${monthDay(day.day)}: ${kcal[i] === null ? 'nothing logged' : `${whole(kcal[i])} calories, protein ${whole(day.food.totals.proteinG ?? 0)} grams`}${burned[i] ? `, burned ${whole(burned[i])}` : ''}`).join('. ');
  const grid = `grid-template-columns:repeat(${days.length},minmax(0,1fr))`;
  return el('figure', {class: 'd-chart'},
    el('div', {role: 'img', 'aria-label': `Calories per day this week, stacked by macro. ${said}.${target ? ` Red line: protein target ${whole(target.targets.proteinG)} grams.` : ''}${anyBurn ? ' Dotted dark line: calories burned.' : ''}`},
      el('div', {class: 'd-plot'}, gridlines(top),
        el('div', {class: 'd-cols', style: grid}, days.map((day, index) => el('div', {class: `d-col ${isToday(day)}`},
          kcal[index] === null ? (day.future ? null : el('i', {class: 'd-stub'})) : [
            el('span', {class: 'd-value'}, whole(kcal[index])),
            el('div', {class: 'd-bar d-stack', style: `height:${pct(kcal[index], top)}`},
              // The day's protein so far, on its own segment, when the segment is tall enough to hold it.
              segments(day.food.energy, (key) => (key === 'proteinG' && day.food.energy[key] / top > 0.07
                ? el('span', {}, `${whole(day.food.totals.proteinG ?? 0)} g`) : null)))],
          burned[index] ? el('i', {class: 'd-burn', style: `bottom:${pct(burned[index], top)}`}) : null))),
        target ? el('div', {class: 'd-target', style: `bottom:${pct(target.targetEnergy.proteinG, top)};left:${(Math.max(firstTarget, 0) / days.length * 100).toFixed(2)}%`}) : null),
      el('div', {class: 'd-x', 'aria-hidden': 'true', style: grid}, days.map((day) => el('span', {class: isToday(day)}, letter(day.day))))),
    rows(days, [
      ...shown.map(([key, label]) => [`${label} g`, `d-m-${key}`, (day) => (day.food.count ? whole(day.food.totals[key] ?? 0) : null)]),
      // Burned and the delta (eaten minus burned) join the table once a source supplies calories burned.
      ...(anyBurn ? [
        ['Burned', 'd-key-burn', (day) => (day.burn?.totalCalories ? whole(day.burn.totalCalories) : null)],
        ['Delta', null, (day) => (day.food.count && day.burn?.totalCalories ? signed((day.food.totals.kcal ?? 0) - day.burn.totalCalories) : null)],
      ] : []),
    ]));
}

function render(next) {
  data = next;
  heading.textContent = `Week ${data.weeks.find((entry) => entry.current).number}`;
  root.replaceChildren(weekChart(data.days.slice(-7)),
    el('p', {class: 'd-more'}, el('a', {href: '/dashboard/day/'}, 'Meal by meal'), ' · ', el('a', {href: '/dashboard/explore/'}, 'Explore')));
}

// The four primary actions. This page cannot capture yet, and says so instead of doing nothing.
const said = document.getElementById('action-note');
document.querySelectorAll('.d-actions button').forEach((button) => button.addEventListener('click', () => {
  said.textContent = `${button.dataset.action} from this page is not connected yet. Use the Helm app.`;
}));

startFeed(root, document.getElementById('status'), render);
