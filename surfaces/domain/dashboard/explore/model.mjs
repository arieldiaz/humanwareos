export const nutrients = {
  kcal: 'Calories', proteinG: 'Protein g', carbsG: 'Carbs g', fatG: 'Fat g', fiberG: 'Fiber g',
  sugarG: 'Sugar g', saturatedFatG: 'Sat. fat g', sodiumMg: 'Sodium mg', alcoholG: 'Alcohol g',
  caffeineMg: 'Caffeine mg', waterMl: 'Water ml'
};
const iso = date => date.toISOString().slice(0,10);
// Calendar arithmetic on assigned local days, independent of browser timezone and DST.
export function bounds(day, unit, step=0) {
  const anchor = new Date(day+'T00:00Z');
  const y=anchor.getUTCFullYear(), m=anchor.getUTCMonth();
  if (unit==='day' || unit==='week') {
    const size=unit==='week'?7:1;
    const start=anchor.getUTCDate() + step*size - ((anchor.getUTCDay()+6)%7)%size;
    return [start,start+size-1].map(d=>iso(new Date(Date.UTC(y,m,d))));
  }
  const size={month:1,quarter:3,year:12}[unit];
  const start=m-m%size+step*size;
  return [iso(new Date(Date.UTC(y,start,1))),iso(new Date(Date.UTC(y,start+size,0)))];
}

export function select(rows, f) {
  const needle=f.search.toLowerCase().trim();
  return rows.filter(r=>{
    if ((f.from && r.day<f.from) || (f.to && r.day>f.to) || (!f.trials && r.day<f.start)) return false;
    if ((f.kind && r.kind!==f.kind) || (f.confidence && r.confidence!==f.confidence)) return false;
    if (needle && ![r.title,...r.items.map(i=>i.name)].some(t=>String(t??'').toLowerCase().includes(needle))) return false;
    if (f.amount==='') return true;
    const v=r.totals[f.metric], n=Number(f.amount);
    return Number.isFinite(v) && (f.op==='gte'?v>=n:f.op==='lte'?v<=n:v===n);
  });
}

export function aggregate(rows, mode) {
  const result={count:rows.length, days:new Set(rows.map(r=>r.day)).size};
  for (const key of Object.keys(nutrients)) {
    const reported=rows.filter(r=>Number.isFinite(r.totals[key]));
    if (!reported.length) continue;
    const divisor=mode==='entry'?reported.length:mode==='avg'?new Set(reported.map(r=>r.day)).size:1;
    const tenths=reported.reduce((n,r)=>n+Math.round(r.totals[key]*10),0);
    result[key]=Math.round(tenths/divisor)/10;
  }
  return result;
}

export const weekdays=['Monday','Tuesday','Wednesday','Thursday','Friday','Saturday','Sunday'];
function label(r, group) {
  if (group==='weekday') return weekdays[(new Date(r.day+'T00:00Z').getUTCDay()+6)%7];
  if (group==='week') return bounds(r.day,group)[0];
  if (group==='month') return r.day.slice(0,7);
  if (group==='year') return r.day.slice(0,4);
  if (group==='quarter') return r.day.slice(0,4)+' Q'+Math.ceil(Number(r.day.slice(5,7))/3);
  return r[group] || 'Unknown';
}

export function groupRows(rows, group, mode) {
  if (!group) return rows.map(r=>({label:r.title,day:r.day,time:r.at.slice(11,16),kind:r.kind,confidence:r.confidence,
    source:r.source,...r.totals,records:[r]}));
  const groups=new Map();
  for (const row of rows) {
    const key=label(row,group);
    if (!groups.has(key)) groups.set(key,[]);
    groups.get(key).push(row);
  }
  return [...groups].map(([label,records])=>({label,records,...aggregate(records,mode)}));
}

export function csv(rows, columns) {
  function cell(value) {
    let text=String(value??'');
    if (typeof value==='string' && /^\s*[=+@\-\t\r\n]/.test(text)) text="'"+text;
    return '"'+text.replaceAll('"','""')+'"';
  }
  return [Object.values(columns),...rows.map(row=>Object.keys(columns).map(k=>row[k]))]
    .map(row=>row.map(cell).join(',')).join('\r\n')+'\r\n';
}
