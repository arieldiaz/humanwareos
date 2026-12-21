// The private dashboard. Draws /dashboard/data.json, which ops/dashboard/dashboard.py builds from the
// health log. Two views of the same data, chosen by the tabs: iPhone (the default: today and the week as
// calories stacked by macro, in one narrow column) and Desktop (the workbench).
// Every sum arrives computed; this file only scales and places.
const DATA_URL = '/dashboard/data.json';
const REFRESH_MS = 60_000;
const STALE_MS = 20 * 60_000;
const view = () => (location.hash === '#desktop' ? 'desktop' : 'iphone');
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
const weekdayLong = (day) => date(day).toLocaleDateString('en-US', {weekday: 'long', month: 'long', day: 'numeric', timeZone: 'UTC'});
const weekdayShort = (day) => date(day).toLocaleDateString('en-US', {weekday: 'short', timeZone: 'UTC'});
const dayNumber = (day) => Number(day.slice(8));
const monthDay = (day) => date(day).toLocaleDateString('en-US', {month: 'short', day: 'numeric', timeZone: 'UTC'});
const hourOf = (stamp) => Number(stamp.slice(11, 13)) + Number(stamp.slice(14, 16)) / 60;
function clock(stamp) {
  const hour = Number(stamp.slice(11, 13));
  return `${hour % 12 || 12}:${stamp.slice(14, 16)} ${hour < 12 ? 'AM' : 'PM'}`;
}
function hours(seconds) {
  const minutes = Math.round(seconds / 60);
  return `${Math.floor(minutes / 60)} h ${String(minutes % 60).padStart(2, '0')} m`;
}
const pct = (value, scale) => `${Math.max(0, Math.min(100, (value / scale) * 100)).toFixed(2)}%`;
// The axis leaves headroom above the larger of the value and its reference, so a dotted line is never the top edge.
const axis = (values, floor = 0) => Math.max(floor, ...values.filter((v) => Number.isFinite(v))) * 1.2 || 1;

const METRICS = {
  proteinG: {label: 'Protein', unit: 'g', cls: 'd-protein', floor: 0},
  kcal: {label: 'Calories', unit: 'kcal', cls: 'd-kcal', floor: 2000},
};

// What a day's dotted line is for a metric: the target the owner set, or for calories what the day burned.
function reference(day, key) {
  if (key === 'kcal') return day.burn?.totalCalories ? {value: day.burn.totalCalories, label: 'burned'} : null;
  return day.targets?.[key] ? {value: day.targets[key], label: 'target'} : null;
}

// One horizontal bar: where the number stands now, with a dotted line at its reference and an optional pace tick.
function meter({key, value, ref, pace, title, foot}) {
  const metric = METRICS[key];
  const scale = axis([value, ref?.value, pace?.value], ref ? 0 : metric.floor);
  const head = el('div', {class: 'd-meter-head'},
    el('span', {class: 'd-meter-name'}, title || metric.label),
    el('span', {class: 'd-meter-val'}, el('b', {}, whole(value)), ref ? ` / ${whole(ref.value)} ${metric.unit}` : ` ${metric.unit}`));
  const bar = el('div', {class: 'd-bar', role: 'img',
    'aria-label': `${title || metric.label}: ${whole(value)} ${metric.unit}${ref ? ` against ${ref.label} ${whole(ref.value)} ${metric.unit}` : ''}`},
    el('i', {class: 'd-bar-fill', style: `width:${pct(value, scale)}`}),
    pace ? el('i', {class: 'd-bar-pace', style: `left:${pct(pace.value, scale)}`}) : null,
    ref ? el('i', {class: 'd-bar-ref', style: `left:${pct(ref.value, scale)}`}) : null);
  const marks = el('div', {class: 'd-bar-marks'},
    pace ? el('span', {class: pace.value / scale < 0.2 ? 'd-mark-start' : '', style: `left:${pct(pace.value, scale)}`}, `${pace.label} ${whole(pace.value)}`) : null,
    ref ? el('span', {class: 'd-ref-label', style: `left:${pct(ref.value, scale)}`}, `${ref.label} ${whole(ref.value)}`) : null,
    !ref ? el('span', {class: 'd-axis-end'}, whole(scale / 1.2)) : null);
  return el('div', {class: `d-meter ${metric.cls}`}, head, bar, marks, foot ? el('p', {class: 'd-note'}, foot) : null);
}

// A bar per day with a dotted reference line. Unlogged days are a dashed stub: unknown, not zero.
function dayBars({days, key, today, compact = false, caption}) {
  const metric = METRICS[key];
  const values = days.map((day) => (day.food.count ? day.food.totals[key] ?? 0 : null));
  const refs = days.map((day) => reference(day, key));
  const scale = axis([...values.filter((v) => v !== null), ...refs.filter(Boolean).map((r) => r.value)], metric.floor);
  const line = refs.findLast(Boolean);
  const firstRef = refs.findIndex(Boolean);
  const plot = el('div', {class: 'd-plot'},
    line ? el('div', {class: 'd-plot-ref', style: `bottom:${pct(line.value, scale)};left:${((Math.max(firstRef, 0)) / days.length * 100).toFixed(2)}%`},
      el('span', {}, `${line.label} ${whole(line.value)} ${metric.unit}`)) : null,
    days.map((day, index) => {
      const value = values[index];
      const state = day.future ? 'd-future' : value === null ? 'd-unlogged' : day.official ? '' : 'd-before';
      const text = day.future ? 'not yet' : value === null ? 'nothing logged' : `${whole(value)} ${metric.unit}`;
      return el('div', {class: `d-col ${state} ${day.day === today ? 'd-today' : ''}`, title: `${monthDay(day.day)}: ${text}`},
        value !== null && !compact ? el('span', {class: 'd-col-value'}, whole(value)) : null,
        day.future ? null : el('i', {class: 'd-col-bar', style: value === null ? '' : `height:${pct(value, scale)}`}));
    }));
  const labels = el('div', {class: 'd-plot-x', 'aria-hidden': 'true'}, days.map((day) => {
    const monday = date(day.day).getUTCDay() === 1;
    return el('span', {class: day.day === today ? 'd-today' : ''},
      compact ? (monday ? monthDay(day.day) : '') : [weekdayShort(day.day).slice(0, 2), el('br'), String(dayNumber(day.day))]);
  }));
  const described = days.filter((d) => !d.future).map((day, i) => `${monthDay(day.day)} ${values[i] === null ? 'nothing logged' : whole(values[i])}`).join(', ');
  return el('figure', {class: `d-chart ${metric.cls} ${compact ? 'd-compact' : ''}`, role: 'img',
    'aria-label': `${metric.label} per day in ${metric.unit}. ${described}.${line ? ` Dotted line: ${line.label} ${whole(line.value)}.` : ''}`},
    el('figcaption', {}, caption || metric.label), plot, labels);
}

const MACROS = [['proteinG', 'Protein'], ['carbsG', 'Carbs'], ['fatG', 'Fat'], ['alcoholG', 'Alcohol']];

// A day's calories stacked by macro, protein at the bottom so its top reads against the dotted protein
// target; a solid tick marks what the day burned. The number above a stack is the calories as logged.
function macroBars({days, today, caption}) {
  const stacks = days.map((day) => (day.food.count && day.food.energy
    ? MACROS.map(([key]) => day.food.energy[key] ?? 0) : null));
  const heights = stacks.map((stack) => (stack ? stack.reduce((sum, value) => sum + value, 0) : null));
  const target = days.findLast((day) => day.targetEnergy?.proteinG);
  const firstTarget = days.findIndex((day) => day.targetEnergy?.proteinG);
  const scale = axis([...heights.filter((value) => value !== null), target?.targetEnergy.proteinG,
    ...days.map((day) => day.burn?.totalCalories)], 400);
  const used = MACROS.filter((_, index) => index < 3 || stacks.some((stack) => stack && stack[index] > 0));
  const plot = el('div', {class: 'd-plot'},
    target ? el('div', {class: 'd-plot-ref', style: `bottom:${pct(target.targetEnergy.proteinG, scale)};left:${(Math.max(firstTarget, 0) / days.length * 100).toFixed(2)}%`},
      el('span', {}, `protein target ${whole(target.targets.proteinG)} g`)) : null,
    days.map((day, index) => {
      const stack = stacks[index];
      const state = day.future ? 'd-future' : !stack ? 'd-unlogged' : day.official ? '' : 'd-before';
      const text = day.future ? 'not yet' : !stack ? 'nothing logged'
        : `${whole(day.food.totals.kcal)} kcal: ${MACROS.map(([key, label], i) => (stack[i] ? `${label.toLowerCase()} ${whole(day.food.totals[key] ?? 0)} g` : null)).filter(Boolean).join(', ')}`
          + (day.burn?.totalCalories ? `; burned ${whole(day.burn.totalCalories)}` : '');
      return el('div', {class: `d-col ${state} ${day.day === today ? 'd-today' : ''}`, title: `${monthDay(day.day)}: ${text}`},
        stack ? el('span', {class: 'd-col-value'}, whole(day.food.totals.kcal)) : null,
        day.future ? null : stack
          ? el('div', {class: 'd-stack', style: `height:${pct(heights[index], scale)}`},
            stack.map((value, i) => (value ? el('i', {class: `d-m-${MACROS[i][0]}`, style: `flex-grow:${value}`}) : null)))
          : el('i', {class: 'd-col-bar'}),
        day.burn?.totalCalories ? el('i', {class: 'd-col-burn', style: `bottom:${pct(day.burn.totalCalories, scale)}`}) : null);
    }));
  const labels = el('div', {class: 'd-plot-x', 'aria-hidden': 'true'}, days.map((day) => el('span', {class: day.day === today ? 'd-today' : ''},
    weekdayShort(day.day).slice(0, 2), el('br'), String(dayNumber(day.day)))));
  const keys = el('ul', {class: 'd-keys', 'aria-hidden': 'true'},
    used.map(([key, label]) => el('li', {}, el('i', {class: `d-m-${key}`}), label)),
    el('li', {}, el('i', {class: 'd-key-target'}), 'Protein target'), el('li', {}, el('i', {class: 'd-key-burn'}), 'Burned'));
  const described = days.filter((day) => !day.future).map((day, i) => `${monthDay(day.day)} ${stacks[i] ? `${whole(day.food.totals.kcal)} calories, ${whole(day.food.totals.proteinG)} grams protein` : 'nothing logged'}`).join('. ');
  return el('figure', {class: 'd-chart d-macros', role: 'img',
    'aria-label': `Calories by macro per day. ${described}.${target ? ` Dotted line: protein target ${whole(target.targets.proteinG)} grams.` : ''}`},
    el('figcaption', {}, caption || 'Calories by macro'), plot, labels, keys);
}

// Today's running total against the clock: a step at each meal, the dotted target, and a line at now.
function throughTheDay(key) {
  const metric = METRICS[key];
  const today = data.days.find((day) => day.day === data.today);
  const ref = reference(today, key);
  const total = today.food.count ? today.food.totals[key] ?? 0 : 0;
  const scale = axis([total, ref?.value], ref ? 0 : metric.floor);
  const now = hourOf(data.generatedAt);
  const x = (hour) => (hour / 24) * 100;
  const y = (value) => 100 - (value / scale) * 100;
  let path = `M0,100`;
  let last = 0;
  for (const point of data.timeline) {
    path += ` H${x(hourOf(point.at)).toFixed(2)} V${y(point[key]).toFixed(2)}`;
    last = point[key];
  }
  path += ` H${x(now).toFixed(2)}`;
  const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
  svg.setAttribute('viewBox', '0 0 100 100');
  svg.setAttribute('preserveAspectRatio', 'none');
  svg.setAttribute('aria-hidden', 'true');
  const add = (tag, attrs) => {
    const node = document.createElementNS('http://www.w3.org/2000/svg', tag);
    for (const [k, v] of Object.entries(attrs)) node.setAttribute(k, v);
    svg.append(node);
  };
  add('path', {d: `${path} V100 Z`, class: 'd-step-area'});
  add('path', {d: path, class: 'd-step-line'});
  add('line', {x1: x(now), x2: x(now), y1: 0, y2: 100, class: 'd-now-line'});
  if (ref) add('line', {x1: 0, x2: 100, y1: y(ref.value), y2: y(ref.value), class: 'd-ref-line'});
  const plot = el('div', {class: 'd-day-plot'}, svg,
    ref ? el('span', {class: 'd-day-ref', style: `bottom:${pct(ref.value, scale)}`}, `${ref.label} ${whole(ref.value)} ${metric.unit}`) : null,
    el('span', {class: 'd-day-now', style: `left:${x(now).toFixed(2)}%`}, `now ${whole(last)} ${metric.unit}`),
    data.timeline.map((point) => el('i', {class: 'd-day-dot', title: `${clock(point.at)}: ${whole(point[key])} ${metric.unit}`,
      style: `left:${x(hourOf(point.at)).toFixed(2)}%;bottom:${pct(point[key], scale)}`})));
  const ticks = el('div', {class: 'd-day-x', 'aria-hidden': 'true'},
    [0, 6, 12, 18, 24].map((hour) => el('span', {style: `left:${x(hour)}%`}, hour === 0 || hour === 24 ? '12a' : hour === 12 ? '12p' : `${hour % 12}${hour < 12 ? 'a' : 'p'}`)));
  const steps = data.timeline.map((point) => `${clock(point.at)} ${whole(point[key])}`).join(', ') || 'nothing logged yet';
  return el('figure', {class: `d-chart d-through ${metric.cls}`, role: 'img',
    'aria-label': `${metric.label} through today: ${steps}.${ref ? ` ${ref.label} ${whole(ref.value)} ${metric.unit}.` : ''}`},
    el('figcaption', {}, `${metric.label} through the day`), plot, ticks);
}

const SOURCE_TEXT = {
  live: (source) => `latest ${monthDay(source.lastAt.slice(0, 10))}, ${clock(source.lastAt)}`,
  waiting: () => 'connected, nothing yet',
  not_connected: (source) => `${source.importer[0].toUpperCase()}${source.importer.slice(1)} not connected`,
  empty: () => 'nothing in the log',
};
const sourceOf = (id) => data.sources.find((source) => source.id === id);
const sourceText = (id) => { const source = sourceOf(id); return SOURCE_TEXT[source.state](source); };

function bodyFacts() {
  const today = data.days.find((day) => day.day === data.today);
  const week = data.weeks.find((entry) => entry.current);
  const latestWeight = data.days.findLast((day) => day.weightKg);
  return [
    {name: 'Sleep', value: today.sleep?.totalSleepSeconds ? hours(today.sleep.totalSleepSeconds) : null,
      detail: today.sleep?.score ? `score ${today.sleep.score}` : null, missing: sourceText('sleep')},
    {name: 'Workouts', value: today.workouts.length ? `${today.workouts.length} today` : week.workouts.count ? 'none today' : null,
      detail: week.workouts.count ? `${week.workouts.count} this week, ${hours(week.workouts.durationSeconds)}` : null, missing: sourceText('workout')},
    {name: 'Burned', value: today.burn?.totalCalories ? `${whole(today.burn.totalCalories)} kcal` : null,
      detail: today.burn?.activeCalories ? `${whole(today.burn.activeCalories)} active` : null, missing: sourceText('burn')},
    {name: 'Weight', value: latestWeight ? `${(latestWeight.weightKg * 2.20462).toFixed(1)} lb` : null,
      detail: latestWeight ? `${latestWeight.weightKg.toFixed(1)} kg, ${monthDay(latestWeight.day)}` : null, missing: sourceText('weight')},
  ];
}

function facts() {
  return el('dl', {class: 'd-facts'}, bodyFacts().map((fact) => el('div', {class: fact.value ? '' : 'd-missing'},
    el('dt', {}, fact.name), el('dd', {}, fact.value || fact.missing, fact.value && fact.detail ? el('small', {}, fact.detail) : null))));
}

function priorities({full}) {
  const review = data.review;
  const week = data.weeks.find((entry) => entry.current);
  const heading = el('h2', {}, `Priorities, week ${week.number}`);
  if (!review) return el('section', {class: 'd-priorities'}, heading, el('p', {class: 'd-empty'}, 'No review file for this week.'));
  const carried = review.carried.reduce((sum, group) => sum + group.items.length, 0);
  return el('section', {class: 'd-priorities'}, heading,
    review.priorities.length ? el('ol', {class: 'd-list'}, review.priorities.map((item) => el('li', {}, item)))
      : el('p', {class: 'd-empty'}, 'None set for this week.'),
    carried ? el('details', {class: 'd-carried', open: full ? true : null},
      el('summary', {}, `${carried} open items carried forward`),
      review.carried.map((group) => el('div', {}, el('h3', {}, `${group.group || 'Open'} (${group.items.length})`),
        el('ul', {}, group.items.map((item) => el('li', {}, item)))))) : null);
}

function todayMeters() {
  const today = data.days.find((day) => day.day === data.today);
  const totals = today.food.totals;
  const proteinRef = reference(today, 'proteinG');
  const gap = proteinRef ? proteinRef.value - (totals.proteinG ?? 0) : null;
  return [
    meter({key: 'proteinG', value: totals.proteinG ?? 0, ref: proteinRef,
      foot: gap === null ? null : gap > 0 ? `${whole(gap)} g to go` : `${whole(-gap)} g over the target`}),
    meter({key: 'kcal', value: totals.kcal ?? 0, ref: reference(today, 'kcal'),
      foot: `Carbs ${whole(totals.carbsG ?? 0)} g, fat ${whole(totals.fatG ?? 0)} g.${reference(today, 'kcal') ? '' : ` Burn line: ${sourceText('burn')}.`}`}),
  ];
}

function weekMeters(week) {
  const out = [];
  const target = week.targets.proteinG;
  const perDay = data.targets.proteinG;
  out.push(meter({key: 'proteinG', title: `Protein, week ${week.number}`, value: week.totals.proteinG,
    ref: target ? {value: target, label: 'week target'} : null,
    pace: target && perDay ? {value: perDay * week.daysElapsed, label: 'through today'} : null,
    foot: `${week.daysLogged} of ${week.daysElapsed} day${week.daysElapsed === 1 ? '' : 's'} logged.`}));
  return out;
}

function mealList() {
  if (!data.meals.length) return el('p', {class: 'd-empty'}, 'Nothing logged yet today.');
  return el('ul', {class: 'd-meals'}, data.meals.map((meal) => el('li', {}, el('details', {},
    el('summary', {}, el('span', {class: 'd-time'}, clock(meal.at)), el('span', {class: 'd-meal-title'}, meal.title),
      el('span', {class: 'd-meal-nums'}, el('b', {}, whole(meal.totals.proteinG)), ' g · ', el('b', {}, whole(meal.totals.kcal)), ' kcal')),
    el('div', {class: 'd-meal-more'},
      el('ul', {}, meal.items.map((item) => el('li', {}, `${item.name}${item.amount ? `, ${item.amount}` : ''}: ${whole(item.proteinG)} g, ${whole(item.kcal)} kcal`))),
      meal.assumptions ? el('p', {class: 'd-note'}, `${meal.confidence ? `Confidence ${meal.confidence}. ` : ''}${meal.assumptions}`) : null)))));
}

function mealTable() {
  if (!data.meals.length) return el('p', {class: 'd-empty'}, 'Nothing logged yet today.');
  const cells = (row) => ['kcal', 'proteinG', 'carbsG', 'fatG'].map((key) => el('td', {class: 'd-num'}, row[key] === undefined ? '' : whole(row[key])));
  const today = data.days.find((day) => day.day === data.today);
  return el('table', {class: 'd-table'},
    el('thead', {}, el('tr', {}, el('th', {}, 'Time'), el('th', {}, 'Meal and items'), el('th', {}, 'Amount'),
      el('th', {class: 'd-num'}, 'kcal'), el('th', {class: 'd-num'}, 'Protein g'), el('th', {class: 'd-num'}, 'Carbs g'), el('th', {class: 'd-num'}, 'Fat g'))),
    el('tbody', {}, data.meals.flatMap((meal) => [
      el('tr', {class: 'd-meal-row'}, el('td', {}, clock(meal.at)),
        el('th', {scope: 'row'}, meal.title, meal.confidence ? el('small', {}, ` ${meal.confidence} confidence`) : null), el('td', {}), ...cells(meal.totals)),
      ...meal.items.map((item) => el('tr', {class: 'd-item-row'}, el('td', {}), el('td', {}, item.name), el('td', {}, item.amount || ''), ...cells(item))),
      meal.assumptions ? el('tr', {class: 'd-item-row'}, el('td', {}), el('td', {colspan: '6', class: 'd-note'}, meal.assumptions)) : null,
    ])),
    el('tfoot', {}, el('tr', {}, el('td', {}), el('th', {scope: 'row'}, 'Today'), el('td', {}), ...cells(today.food.totals))));
}

function weeksTable() {
  const average = (week, key) => (week.daysLogged ? whole(week.totals[key] / week.daysLogged) : '');
  return el('table', {class: 'd-table'},
    el('thead', {}, el('tr', {}, el('th', {}, 'Week'), el('th', {class: 'd-num'}, 'Days logged'), el('th', {class: 'd-num'}, 'Protein g/day'),
      el('th', {class: 'd-num'}, 'kcal/day'), el('th', {class: 'd-num'}, 'Workouts'), el('th', {class: 'd-num'}, 'Sleep'), el('th', {class: 'd-num'}, 'Burned/day'))),
    el('tbody', {}, data.weeks.toReversed().map((week) => el('tr', {class: week.current ? 'd-meal-row' : ''},
      el('th', {scope: 'row'}, `${week.number}`, el('small', {}, ` ${monthDay(week.firstDay)} to ${monthDay(week.lastDay)}`)),
      el('td', {class: 'd-num'}, `${week.daysLogged} of ${week.daysElapsed}`),
      el('td', {class: 'd-num'}, average(week, 'proteinG')), el('td', {class: 'd-num'}, average(week, 'kcal')),
      el('td', {class: 'd-num'}, week.workouts.count ? `${week.workouts.count}` : ''),
      el('td', {class: 'd-num'}, week.sleepAverageSeconds ? hours(week.sleepAverageSeconds) : ''),
      el('td', {class: 'd-num'}, week.burnAverageCalories ? whole(week.burnAverageCalories) : '')))));
}

function sources() {
  return el('ul', {class: 'd-sources'}, data.sources.map((source) => el('li', {class: `d-source-${source.state}`},
    el('b', {}, source.label), ' ', SOURCE_TEXT[source.state](source))));
}

function dayLine() {
  const start = data.trackingStart;
  const count = start && data.today >= start ? Math.round((date(data.today) - date(start)) / 86_400_000) + 1 : null;
  return el('header', {class: 'd-day'}, el('h2', {}, weekdayLong(data.today)),
    el('p', {}, [count ? `Day ${count} of tracking` : null, `week ${data.weeks.find((week) => week.current).number}`].filter(Boolean).join(' · ')));
}

const LEGEND = 'A stack is the calories each macro supplies (4, 4 and 9 kcal a gram), protein at the bottom; the number above it is the calories as logged, which can differ a little. Dotted line: the protein target. Solid tick: what the day burned. Dashed stub: nothing logged, which is not the same as nothing eaten. Outlined bar: before tracking began.';

// A calorie axis with three or four round gridlines.
function ticksFor(top) {
  const step = [50, 100, 250, 500, 1000, 2000].find((size) => top / size <= 4) || 2500;
  const ticks = [];
  for (let value = 0; value <= top; value += step) ticks.push(value);
  return ticks;
}

// The app's chart: stacks of calories by macro on a gridded calorie axis, a dotted protein target, and a
// solid tick at what a day burned. One day for Today, seven for the week.
function appChart({days, today, height, labelTarget}) {
  const stacks = days.map((day) => (day.food.count && day.food.energy ? MACROS.map(([key]) => day.food.energy[key] ?? 0) : null));
  const heights = stacks.map((stack) => (stack ? stack.reduce((sum, value) => sum + value, 0) : null));
  const target = days.findLast((day) => day.targetEnergy?.proteinG);
  const top = Math.max(400, ...heights.filter((value) => value !== null), target?.targetEnergy.proteinG ?? 0,
    ...days.map((day) => day.burn?.totalCalories ?? 0)) * 1.15;
  const plot = el('div', {class: 'd-app-plot', style: `height:${height}px`},
    ticksFor(top).map((tick) => el('div', {class: 'd-app-grid', style: `bottom:${pct(tick, top)}`}, el('span', {}, whole(tick)))),
    el('div', {class: 'd-app-cols'}, days.map((day, index) => el('div', {class: `d-app-col ${day.official ? '' : 'd-app-before'}`},
      stacks[index] ? el('div', {class: 'd-app-stack', style: `height:${pct(heights[index], top)}`},
        stacks[index].map((value, i) => (value ? el('i', {class: `d-m-${MACROS[i][0]}`, style: `flex-grow:${value}`}) : null))) : null,
      day.burn?.totalCalories ? el('i', {class: 'd-app-burn', style: `bottom:${pct(day.burn.totalCalories, top)}`}) : null))),
    target ? el('div', {class: 'd-app-target', style: `bottom:${pct(target.targetEnergy.proteinG, top)}`},
      labelTarget ? el('span', {}, `protein ${whole(target.targets.proteinG)} g`) : null) : null);
  const axis = days.length > 1 ? el('div', {class: 'd-app-x', 'aria-hidden': 'true'}, days.map((day) =>
    el('span', {class: day.day === today ? 'd-app-today' : ''}, `${weekdayShort(day.day).slice(0, 2)} ${dayNumber(day.day)}`))) : null;
  const said = days.filter((day) => !day.future).map((day, i) => (stacks[i]
    ? `${monthDay(day.day)}: ${whole(day.food.totals.kcal)} calories, ${whole(day.food.totals.proteinG)} grams protein`
    : `${monthDay(day.day)}: nothing logged`)).join('. ');
  return el('div', {class: 'd-app-chart', role: 'img', 'aria-label': `Calories by macro. ${said}.${target ? ` Dotted line: protein target ${whole(target.targets.proteinG)} grams.` : ''}`}, plot, axis);
}

function legendRow(swatch, name, value, detail) {
  return el('div', {class: 'd-app-legend-row'}, el('i', {class: `d-app-swatch ${swatch}`}),
    el('div', {}, el('span', {class: 'd-app-legend-name'}, name),
      el('div', {}, el('b', {}, value), detail ? el('small', {}, ` ${detail}`) : null)));
}

// The iPhone view: today as one stack beside its legend, then the week, then what was eaten.
function phoneView() {
  const today = data.days.find((day) => day.day === data.today);
  const week = data.days.slice(-7);
  const elapsed = week.filter((day) => !day.future);
  const logged = elapsed.filter((day) => day.food.count);
  const totals = today.food.totals;
  const energy = today.food.energy || {};
  const targetGrams = today.targets?.proteinG;
  const left = targetGrams ? targetGrams - (totals.proteinG ?? 0) : null;
  const burned = today.burn?.totalCalories;
  const burnNote = sourceText('burn');
  return el('div', {class: 'd-phone'}, dayLine(),
    el('section', {},
      el('div', {class: 'd-app-head'}, el('h2', {}, 'Today'), el('span', {}, el('b', {}, whole(totals.kcal ?? 0)), ' kcal')),
      el('div', {class: 'd-app-today'}, appChart({days: [today], today: data.today, height: 190}),
        el('div', {class: 'd-app-legend'},
          // Top of the stack first, as it is drawn.
          MACROS.filter(([key]) => key in energy).toReversed().map(([key, label]) =>
            legendRow(`d-m-${key}`, label, `${whole(totals[key] ?? 0)} g`, `${whole(energy[key])} kcal`)),
          el('hr'),
          targetGrams ? legendRow('d-app-swatch-target', 'Protein target', `${whole(targetGrams)} g`,
            left > 0 ? `${whole(left)} g to go` : `${whole(-left)} g over`) : null,
          legendRow('d-app-swatch-burn', 'Burned', burned ? `${whole(burned)} kcal` : 'no data'))),
      today.food.count ? null : el('p', {class: 'd-note'}, 'Nothing logged yet today.'),
      burned ? null : el('p', {class: 'd-note'}, `No burned line yet: ${burnNote}.`)),
    el('section', {},
      el('div', {class: 'd-app-head'}, el('h2', {}, 'This week'),
        el('small', {}, `${logged.length} of ${elapsed.length} day${elapsed.length === 1 ? '' : 's'} logged`)),
      appChart({days: week, today: data.today, height: 180, labelTarget: true}),
      el('ul', {class: 'd-keys d-app-keys', 'aria-hidden': 'true'},
        MACROS.slice(0, 3).map(([key, label]) => el('li', {}, el('i', {class: `d-m-${key}`}), label)),
        el('li', {}, el('i', {class: 'd-key-target'}), 'Protein target'), el('li', {}, el('i', {class: 'd-key-burn'}), 'Burned'))),
    el('section', {}, el('h2', {}, 'Meals today'), mealList()),
    el('section', {}, el('h2', {}, 'Body'), facts()),
    priorities({full: false}),
    el('p', {class: 'd-note d-legend'}, LEGEND));
}

function wideView() {
  const week = data.weeks.find((entry) => entry.current);
  const days = data.days.slice(-7);
  return el('div', {class: 'd-wide'},
    el('div', {class: 'd-wide-head'}, dayLine(), sources()),
    el('div', {class: 'd-grid'},
      el('section', {class: 'd-today-col'}, el('h2', {}, 'Today'), todayMeters(), throughTheDay('proteinG'), throughTheDay('kcal'), facts()),
      el('section', {class: 'd-week-col'}, el('h2', {}, `Week ${week.number}`),
        el('div', {class: 'd-pair'}, macroBars({days, today: data.today}), dayBars({days, key: 'proteinG', today: data.today})),
        weekMeters(week),
        el('h2', {}, 'Five weeks'),
        el('div', {class: 'd-pair'}, dayBars({days: data.days, key: 'proteinG', today: data.today, compact: true}),
          dayBars({days: data.days, key: 'kcal', today: data.today, compact: true})),
        weeksTable())),
    el('div', {class: 'd-grid d-grid-lower'},
      el('section', {}, el('h2', {}, 'Meals today, by item'), mealTable()),
      priorities({full: true})),
    el('p', {class: 'd-note d-legend'}, `${LEGEND} Weekly averages count logged days only.`));
}

function render() {
  if (!data) return;
  const current = view();
  document.querySelectorAll('[data-view]').forEach((link) => {
    if (link.dataset.view === current) link.setAttribute('aria-current', 'page'); else link.removeAttribute('aria-current');
  });
  root.replaceChildren(current === 'desktop' ? wideView() : phoneView());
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

window.addEventListener('hashchange', render);
document.addEventListener('visibilitychange', () => { if (!document.hidden) load(); });
setInterval(load, REFRESH_MS);
load();
