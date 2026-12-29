import {el, clock, monthDay, whole, startFeed, mountTabs} from '../shared.js';
import {icons, unit, convert, tone, elapsed, dayAt, fortnight, sportColor, splits} from './model.mjs';

const $ = id => document.getElementById(id);
const pick = $('session'), sport = $('sport'), filter = $('filter'), metric = $('metric');
const icon = name => icons[name] || '🏅';
const label = name => icon(name) + ' ' + name;
const stamp = row => row.day + ' · ' + clock(row.at);
const number = n => n == null ? '—' : n.toLocaleString('en-US', {maximumFractionDigits:2});
const distance = (m, s) => m == null ? '—' : number(convert(m,s)) + ' ' + unit(s);
const human = key => key.replaceAll('_',' ').replace(/([a-z])([A-Z])/g,'$1 $2');
function duration(seconds) {
  if (seconds == null) return '—';
  const n = Math.round(seconds);
  return Math.floor(n / 60) + ':' + String(n % 60).padStart(2,'0');
}
let data, end, logPage = 0, healthPage = 0;

function svg(tag, attrs, text) {
  const node = document.createElementNS('http://www.w3.org/2000/svg', tag);
  for (const [name,value] of Object.entries(attrs)) node.setAttribute(name,value);
  if (text) node.textContent = text;
  return node;
}

function plot() {
  const s = sport.value;
  const candidates = data.workouts.filter(w => w.sport === s && w.distanceMeters > 0 && elapsed(w) > 0);
  const rows = pick.value ? candidates.filter(w=>w.at===pick.value) : candidates;
  const root = $('plot');
  root.style.setProperty('--sport',sportColor(s));
  if (!rows.length) {
    root.replaceChildren(el('p',{class:'d-empty'},'No timed distances recorded for this sport.'));
    return;
  }
  const width = root.clientWidth, right = width - 20, bottom = 241, left = 56;
  const graph = svg('svg', {viewBox:'0 0 ' + width + ' 278',role:'img',
    'aria-label':s + ': distance in ' + unit(s) + ' by elapsed minutes. Samples listed in workout history.'});
  const maxTime = Math.ceil(Math.max(...rows.map(elapsed)) / 240) * 240;
  const meters = Math.max(...rows.map(w => Math.max(w.distanceMeters, w.track?.at(-1)?.[1] || 0)));
  const step = s === 'swimming' ? (meters < 360 ? 25 : 100) : 0.1;
  const top = Math.ceil(convert(meters,s) / (step * 4)) * step * 4;
  const x = t => left + (right-left) * t / maxTime;
  const y = m => bottom - (bottom-12) * convert(m,s) / top;
  for (let i=0; i<=4; i++) {
    const h = bottom - (bottom-12)*i/4;
    graph.append(svg('line',{x1:left,y1:h,x2:right,y2:h,stroke:'var(--line)'}),
      svg('text',{x:left-7,y:h+4,'text-anchor':'end'},number(top*i/4)),
      svg('text',{x:x(maxTime*i/4),y:259,'text-anchor':'middle'},number(maxTime*i/240)));
  }
  graph.append(svg('text',{x:(left+right)/2,y:276,'text-anchor':'middle'},'Time from start (min)'));
  const readout = el('output',{},'Tap or hover to inspect a workout.');
  const points = [];
  let summaries = 0;
  for (const w of rows) {
    const group = svg('g',{class:'trace'});
    let a = left, b = bottom;
    const lines = new Map();
    if (!w.track?.length) summaries++;
    for (const [t,m,bpm] of w.track?.length ? w.track : [[elapsed(w),w.distanceMeters]]) {
      const u = x(t), v = y(m);
      points.push({u,v,w,t,m,bpm});
      if (w.track?.length) {
        const color = tone(bpm);
        const segment = 'M' + a + ',' + b + 'L' + u + ',' + v;
        lines.set(color,(lines.get(color) || '') + segment);
      }
      a = u; b = v;
    }
    for (const [color,d] of lines) {
      group.append(svg('path',{d,fill:'none',stroke:'var(--'+color+')','stroke-width':2.6,
        'stroke-linecap':'round','stroke-dasharray':color === 'muted' ? '3 4' : 'none'}));
    }
    group.append(svg('circle',{cx:a,cy:b,r:4,fill:'var(--bg)',stroke:'var(--sport)','stroke-width':3}));
    graph.append(group);
  }
  const cursor = svg('circle',{r:5,fill:'var(--ink)',visibility:'hidden','pointer-events':'none'});
  graph.append(cursor);
  graph.onpointermove = graph.onpointerdown = event => {
    const box = graph.getBoundingClientRect();
    const cost = p => (p.u-event.clientX+box.left)**2 + (p.v-event.clientY+box.top)**2;
    const p = points.reduce((best,p) => cost(p)<cost(best) ? p : best);
    cursor.setAttribute('cx',p.u);
    cursor.setAttribute('cy',p.v);
    cursor.setAttribute('visibility','visible');
    readout.textContent = [stamp(p.w),duration(p.t),distance(p.m,s),p.bpm ? p.bpm+' bpm' : 'No interval HR'].join(' · ');
  };
  const bands = [['cool','<110'],['mid','110–139'],['warm','140–159'],['hot','160+'],['muted','No HR']];
  root.replaceChildren(el('div',{class:'key'},el('b',{},rows.length + (rows.length===1?' session · ':' sessions · ') + (s==='swimming'?'yards':'miles')),'BPM',
    bands.map(([color,text]) => el('span',{},el('i',{class:color==='muted'?'missing':'',style:'color:var(--'+color+')'}),text))),
    graph,readout,rows.length===1 && rows[0].track?.length ? intervals(rows[0]) : "",summaries && el('p',{class:'d-note'},'○ ' + summaries + ' totals only. Without timed samples, points show recorded duration and distance, not pace.') || '');
}

function button(text,disabled,run) {
  const node = el('button',{type:'button',disabled},text);
  node.onclick = run;
  return node;
}
function pager(title,older,newer,move) {
  return el('div',{class:'tools'},button('‹ Older',!older,()=>move(1)),el('span',{},title),button('Newer ›',!newer,()=>move(-1)));
}
function daily(rows) {
  const days = fortnight(rows,end);
  const max = Math.max(1,...days.map(d=>d.seconds));
  const move = n => { end = dayAt(end,-14*n); daily(rows); };
  $('daily').replaceChildren(pager(monthDay(days[0].day)+' – '+monthDay(end)+', '+end.slice(0,4),
    rows.some(w=>w.day<days[0].day),end<data.today,move),
    el('div',{class:'days'},days.map(({day,sessions,seconds}) => {
      const sports = sessions.map(w=>w.sport);
      const info = [day,...sports,duration(seconds)].join(' · ');
      return el('div',{title:info,'aria-label':info},el('span',{},sports.map(icon).join('')),
        el('b',{},!sports.length?'–':seconds==null?'?':whole(seconds/60)),
        el('div',{class:'stack',style:'height:'+(seconds ? Math.max(2,92*seconds/max) : 0)+'px'},
          sessions.map(w=>el('i',{title:label(w.sport)+' · '+duration(w.durationSeconds),
            style:'--sport:'+sportColor(w.sport)+';flex:'+ (w.durationSeconds || 0)}))),
        el('small',{},day.slice(-2)));
    })),el('p',{class:'d-note'},'One icon per session · – no workout logged · ? duration missing'));
}

function table(headers, rows) {
  return el('table',{},el('thead',{},el('tr',{},headers.map(h=>el('th',{scope:'col'},h)))),
    el('tbody',{},rows.map(row=>el('tr',{},row.map(cell=>el('td',{},cell))))));
}
function paged(root,headers,rows,page,render,change) {
  const first = page*50, last = Math.min(first+50,rows.length);
  root.replaceChildren(el('div',{class:'scroll',tabindex:0},table(headers,rows.slice(first,last).map(render))));
  if (rows.length>50) root.append(pager((first+1)+'–'+last+' of '+rows.length,last<rows.length,page>0,change));
}
function intervals(w) {
  const details = el('details',{},el('summary',{},w.track.length+' timed samples · '+stamp(w)));
  details.ontoggle = () => {
    if (details.open && details.children.length===1) details.append(el('div',{class:'scroll',tabindex:0},
      table(['Elapsed','Distance','Split time','Split distance','BPM'],splits(w.track).map(r=>[
        duration(r.t),distance(r.m,w.sport),duration(r.seconds),w.sport==="swimming" ? distance(r.meters,w.sport) : number(r.meters)+" m",number(r.bpm)]))));
  };
  return details;
}
function session(w) {
  const date = w.track?.length ? intervals(w) : stamp(w);
  return [date,el('span',{class:'sport',style:'--sport:'+sportColor(w.sport)},label(w.sport)),
    duration(w.durationSeconds),duration(w.elapsedSeconds),distance(w.distanceMeters,w.sport),
    number(w.calories),number(w.averageBpm),w.via || '—',w.source];
}
function history() {
  const rows = data.workouts.filter(w=>!filter.value || w.sport===filter.value);
  daily(rows);
  $('sessions').textContent = 'Workout history · '+rows.length;
  paged($('log'),['Start','Sport','Active min:sec','Elapsed','Distance','kcal','Avg BPM','Device / app','Source'],
    rows,logPage,session,n=>{ logPage+=n; history(); });
}
function health() {
  const rows = data.readings.filter(r=>r.name===metric.value);
  const fields = [...new Set(rows.flatMap(r=>Object.keys(r.values)))];
  paged($('readings'),['Recorded',...fields.map(human),'Device / app','Source'],rows,healthPage,
    r=>[stamp(r),...fields.map(key=>typeof r.values[key]==='number'?number(r.values[key]):r.values[key]??'—'),r.via||'—',r.source],
    n=>{ healthPage+=n; health(); });
}
function choices(select,values,format,initial) {
  const value = select.value || (values.includes(initial) ? initial : values[0]);
  select.replaceChildren(...values.map(v=>el('option',{value:v},format(v))));
  if (values.includes(value)) select.value = value;
}
function comparison() {
  const rows = data.workouts.filter(w=>w.sport===sport.value && w.distanceMeters>0 && elapsed(w)>0);
  const names = new Map(rows.map(w=>[w.at,stamp(w)+' · '+distance(w.distanceMeters,w.sport)]));
  choices(pick,['',...names.keys()],v=>names.get(v) || 'All sessions','');
  pick.disabled = !rows.length;
  sport.style.setProperty('--sport',sportColor(sport.value));
  filter.style.setProperty('--sport',filter.value?sportColor(filter.value):'var(--line)');
  plot();
}
function render(next) {
  const first = !data;
  if (data && data.generatedAt===next.generatedAt) return;
  if (!data || end===data.today) end = next.today;
  data = next;
  const newest = (a,b)=>Date.parse(b.at)-Date.parse(a.at);
  data.workouts.sort(newest);
  data.readings.sort(newest);
  const sports = [...new Set(data.workouts.map(w=>w.sport))].sort();
  choices(sport,sports,label,'swimming');
  choices(filter,['',...sports],s=>s?label(s):'All sports','');
  choices(metric,[...new Set(data.readings.map(r=>r.name))].sort(),human,'sleep');
  const at = data.appleHealthAt;
  const stale = at && Date.now()-Date.parse(at)>86400000;
  $('sync').toggleAttribute('data-stale',Boolean(stale));
  $('sync').textContent = at ? 'Apple Health last imported '+monthDay(at.slice(0,10))+' · '+clock(at)
    + (stale ? ' · Over 24 hours ago. Open Helm on iPhone → Settings → Apple Health → Sync now.' : '')
    : 'No Apple Health import time available.';
  comparison(); history(); health();
  if (first && location.hash==='#health') $('health').scrollIntoView();
}
pick.onchange = plot;
sport.onchange = () => { filter.value=sport.value; filter.onchange(); };
filter.onchange = () => {
  if (filter.value) sport.value=filter.value;
  end=data.today; logPage=0; pick.value=''; comparison(); history();
};
metric.onchange = () => { healthPage=0; health(); };
window.addEventListener('resize',()=>{ if (data) plot(); });
startFeed($('history'),$('status'),render,'/dashboard/history.json');
mountTabs(null);
