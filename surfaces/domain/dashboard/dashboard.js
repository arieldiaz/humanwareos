// The dashboard's home: the day, one chart of the current week, and the four primary actions. The
// chart's axis is calories: each day is the calories as logged, stacked by macro with protein at the
// bottom and the day's protein in grams written on that segment. A very thin dotted red line marks the
// protein target (its grams at 4 kcal each), and a dotted dark line what each day burned, so the gap
// above a bar is the deficit.
import {PALETTES, MACROS, el, whole, signed, date, weekday, monthDay, longDay, pct, gridlines, segments, choosePalette, startFeed} from '/dashboard/shared.js';

const root = document.getElementById('dashboard');
let data = null;

const isToday = (day) => (day.day === data.today ? 'd-today' : '');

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
  const top = Math.max(800, ...kcal.filter((value) => value !== null), ...burned.filter((value) => value !== null),
    target?.targetEnergy.proteinG ?? 0) * 1.12;
  const shown = MACROS.filter(([key], index) => index < 3 || days.some((day) => day.food.count && day.food.energy?.[key] > 0));
  const said = days.filter((day) => !day.future).map((day, i) => `${monthDay(day.day)}: ${kcal[i] === null ? 'nothing logged' : `${whole(kcal[i])} calories, protein ${whole(day.food.totals.proteinG ?? 0)} grams`}${burned[i] ? `, burned ${whole(burned[i])}` : ''}`).join('. ');
  const burnSource = data.sources.find((source) => source.id === 'burn');
  return el('figure', {class: 'd-chart'},
    el('figcaption', {}, el('b', {}, 'Calories'), ' by macro, with protein in grams'),
    el('div', {role: 'img', 'aria-label': `Calories per day, stacked by macro. ${said}.${target ? ` Dotted red line: protein target ${whole(target.targets.proteinG)} grams.` : ''} Dotted dark line: calories burned.`},
      el('div', {class: 'd-plot'}, gridlines(top),
        el('div', {class: 'd-cols', style: `grid-template-columns:repeat(${days.length},minmax(0,1fr))`}, days.map((day, index) => el('div', {class: `d-col ${isToday(day)}`},
          kcal[index] === null ? (day.future ? null : el('i', {class: 'd-stub'})) : [
            el('span', {class: 'd-value'}, whole(kcal[index])),
            el('div', {class: 'd-bar d-stack', style: `height:${pct(kcal[index], top)}`},
              // The day's protein so far, on its own segment, when the segment is tall enough to hold it.
              segments(day.food.energy, (key) => (key === 'proteinG' && day.food.energy[key] / top > 0.07
                ? el('span', {}, `${whole(day.food.totals.proteinG ?? 0)} g`) : null)))],
          burned[index] ? el('i', {class: 'd-burn', style: `bottom:${pct(burned[index], top)}`}) : null))),
        target ? el('div', {class: 'd-target', style: `bottom:${pct(target.targetEnergy.proteinG, top)};left:${(Math.max(firstTarget, 0) / days.length * 100).toFixed(2)}%`},
          el('span', {}, `protein target ${whole(target.targets.proteinG)} g`)) : null),
      el('div', {class: 'd-x', 'aria-hidden': 'true', style: `grid-template-columns:repeat(${days.length},minmax(0,1fr))`},
        days.map((day) => el('span', {class: isToday(day)}, `${weekday(day.day)} ${Number(day.day.slice(8))}`)))),
    rows(days, [
      ...shown.map(([key, label]) => [`${label} g`, `d-m-${key}`, (day) => (day.food.count ? whole(day.food.totals[key] ?? 0) : null)]),
      ['Burned', 'd-key-burn', (day) => (day.burn?.totalCalories ? whole(day.burn.totalCalories) : null)],
      ['Delta', null, (day) => (day.food.count && day.burn?.totalCalories ? signed((day.food.totals.kcal ?? 0) - day.burn.totalCalories) : null)],
    ]),
    burnSource && burnSource.state !== 'live'
      ? el('p', {class: 'd-note'}, 'Burned and delta fill in when a source supplies calories burned. Delta is eaten minus burned: below zero is a deficit.') : null);
}

// The day: the date, and where today stands on the two numbers the chart tracks.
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
      button.addEventListener('click', () => { choosePalette(id); render(data); });
      return button;
    }));
}

function render(next) {
  data = next;
  const today = data.days.find((day) => day.day === data.today);
  const week = data.weeks.find((entry) => entry.current);
  root.replaceChildren(dayHeader(today, week), weekChart(data.days.slice(-7)),
    el('p', {class: 'd-more'}, el('a', {href: '/dashboard/day/'}, 'Today, meal by meal →')),
    palettePicker());
}

// The four primary actions. This page cannot capture yet, and says so instead of doing nothing.
const said = document.getElementById('action-note');
document.querySelectorAll('.d-actions button').forEach((button) => button.addEventListener('click', () => {
  said.textContent = `${button.dataset.action} from this page is not connected yet. Use the Helm app.`;
}));

startFeed(root, document.getElementById('status'), render);
