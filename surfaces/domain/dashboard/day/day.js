// A second page of the dashboard, not part of the home: today as a waterfall. Each thing eaten or drunk is
// a bar that starts where the day stood before it and rises by its calories, stacked by macro, in time
// order, with its type underneath; the last column is the day so far.
import {MACROS, el, whole, longDay, pct, gridlines, segments, startFeed} from '/dashboard/shared.js';

const root = document.getElementById('dashboard');

// "1:07p": short enough to sit under a narrow column.
function shortClock(stamp) {
  const hour = Number(stamp.slice(11, 13));
  return `${hour % 12 || 12}:${stamp.slice(14, 16)}${hour < 12 ? 'a' : 'p'}`;
}

function waterfall(data) {
  const today = data.days.find((day) => day.day === data.today);
  const meals = data.meals;
  const total = today.food.count ? today.food.totals.kcal ?? 0 : 0;
  const burned = today.burn?.totalCalories ?? null;
  const top = Math.max(800, total, burned ?? 0) * 1.12;
  // Where the day stood before each entry.
  const before = [];
  meals.reduce((sum, meal) => { before.push(sum); return sum + (meal.totals.kcal ?? 0); }, 0);
  const columns = meals.length + 1;
  const grid = `grid-template-columns:repeat(${columns},minmax(0,1fr))`;
  const step = (meal, index) => el('div', {class: 'd-col'},
    // The level carried in from the entry before, and out to the one after.
    index ? el('i', {class: 'd-carry', style: `bottom:${pct(before[index], top)};left:0;right:50%`}) : null,
    el('i', {class: 'd-carry', style: `bottom:${pct(before[index] + (meal.totals.kcal ?? 0), top)};left:50%;right:0`}),
    el('div', {class: 'd-float', style: `bottom:${pct(before[index], top)};height:${pct(meal.totals.kcal ?? 0, top)}`},
      el('span', {class: 'd-value'}, `+${whole(meal.totals.kcal ?? 0)}`),
      // A feed built before entries carried their macro split draws the bar plain for a minute or two.
      el('div', {class: `d-bar d-stack ${meal.energy ? '' : 'd-plain'}`}, segments(meal.energy))));
  const said = meals.map((meal, index) => `${shortClock(meal.at)} ${meal.kind}, ${meal.title}: ${whole(meal.totals.kcal ?? 0)} calories, running total ${whole(before[index] + (meal.totals.kcal ?? 0))}`).join('. ');
  const row = (label, swatch, value, last) => el('tr', {}, el('th', {scope: 'row'}, swatch ? el('i', {class: swatch}) : null, label),
    meals.map((meal, index) => el('td', {}, value(meal, index))), el('td', {class: 'd-today'}, last));
  const shown = MACROS.filter(([key], index) => index < 3 || (today.food.energy?.[key] ?? 0) > 0);
  return el('figure', {class: 'd-chart'},
    el('figcaption', {}, el('b', {}, 'Today, meal by meal'), ' calories by macro, as they stacked up'),
    meals.length ? null : el('p', {class: 'd-empty'}, 'Nothing logged yet today.'),
    el('div', {role: 'img', 'aria-label': `Calories through today, one bar for each entry. ${said || 'Nothing logged yet'}. Total ${whole(total)} calories.`},
      el('div', {class: 'd-plot'}, gridlines(top),
        el('div', {class: 'd-cols', style: grid}, meals.map(step),
          el('div', {class: 'd-col d-today'},
            total ? [el('span', {class: 'd-value'}, whole(total)), el('div', {class: 'd-bar d-stack', style: `height:${pct(total, top)}`}, segments(today.food.energy))] : null)),
        burned ? el('div', {class: 'd-burn', style: `bottom:${pct(burned, top)}`}) : null),
      el('div', {class: 'd-x', 'aria-hidden': 'true', style: grid},
        meals.map((meal) => el('span', {}, shortClock(meal.at))), el('span', {class: 'd-today'}, 'Total'))),
    el('table', {class: 'd-rows'}, el('tbody', {},
      row('Type', null, (meal) => meal.kind, ''),
      row('kcal', null, (meal) => whole(meal.totals.kcal ?? 0), whole(total)),
      shown.map(([key, label]) => row(`${label} g`, `d-m-${key}`, (meal) => whole(meal.totals[key] ?? 0), today.food.count ? whole(today.food.totals[key] ?? 0) : '')),
      row('Running', null, (meal, index) => whole(before[index] + (meal.totals.kcal ?? 0)), ''),
      burned ? row('Burned', 'd-key-burn', () => '', whole(burned)) : null)),
    el('ol', {class: 'd-entries'}, meals.map((meal) => el('li', {}, el('b', {}, shortClock(meal.at)), ` ${meal.title}`,
      el('span', {}, ` ${meal.kind} · ${whole(meal.totals.kcal ?? 0)} kcal · ${whole(meal.totals.proteinG ?? 0)} g protein`)))));
}

function render(data) {
  root.replaceChildren(
    el('header', {class: 'd-day'}, el('div', {}, el('h2', {}, longDay(data.today)),
      el('p', {}, el('a', {href: '/dashboard/'}, '← Home')))),
    waterfall(data));
}

startFeed(root, document.getElementById('status'), render);
