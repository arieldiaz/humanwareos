import {nutrients, bounds, select, aggregate, groupRows, csv, weekdays} from './model.mjs';
const $=id=>document.getElementById(id);
const fields=['from','to','kind','confidence','metric','op','amount','search','group','agg'];
const defaults=['kcal','proteinG','carbsG','fatG'];
let data, shown=new Set(defaults), sort='day', direction=-1, rows=[], columns={}, loading=false;
const fmt=n=>typeof n==='number'?n.toLocaleString('en-US',{maximumFractionDigits:1}):n??'—';
function el(tag,text) {
  const node=document.createElement(tag);
  if (text!=null) node.textContent=text;
  return node;
}
function button(label,action) {
  const node=el('button',label);
  node.onclick=action;
  return node;
}
function options(id,values) {
  const old=$(id).value;
  $(id).replaceChildren(...Object.entries(values).map(([k,v])=>new Option(v,k)));
  if (Object.hasOwn(values,old)) $(id).value=old;
}
options('metric',nutrients);
function stamp() {
  if (!data) return;
  const age=Date.now()-Date.parse(data.generatedAt);
  const stale=!Number.isFinite(age)||age>1200000;
  $('fresh').classList.toggle('warn',stale||!!data.unreadableLines);
  $('fresh').textContent=(stale?'Stale · ':'')+'Updated '+data.generatedAt.slice(0,16).replace('T',' ')+' · '+data.timeZone+
    (data.unreadableLines?' · Incomplete: '+data.unreadableLines+' unreadable lines':'');
}
async function refresh() {
  if (loading) return;
  loading=true;
  $('refresh').disabled=true;
  try {
    const response=await fetch('/dashboard/data.json',{cache:'no-store'});
    if (!response.ok) throw Error('unavailable');
    const d=await response.json();
    if (!Array.isArray(d.mealHistory) || !d.generatedAt || !d.today) throw Error('unavailable');
    if (data?.generatedAt!==d.generatedAt) {
      const first=!data;
      if ($('sheet').open && $('detailsTitle').textContent!=='Nutrient columns') {
        $('sheet').close();
        $('details').replaceChildren();
      }
      data=d;
      for (const id of ['kind','confidence']) {
        const values=[...new Set(d.mealHistory.map(r=>r[id]).filter(Boolean))].sort();
        options(id,{'':id==='kind'?'All kinds':'Any confidence',...Object.fromEntries(values.map(v=>[v,v]))});
      }
      if (first || $('period').value==='all') range('all');
      else render();
    }
    $('tools').disabled=false;
    stamp();
  } catch {
    data=null;
    $('tools').disabled=$('csv').disabled=true;
    $('sheet').close();
    $('details').replaceChildren();
    $('fresh').classList.add('warn');
    $('fresh').textContent='Meal data unavailable. Try Refresh.';
    $('count').textContent='';
    rows=[];
    for (const section of document.querySelectorAll('thead,tbody,tfoot')) section.replaceChildren();
  } finally {
    loading=false;
    $('refresh').disabled=false;
  }
}
function range(unit,step=0) {
  if (!data) return;
  $('period').value=unit;
  if (unit==='all') {
    $('from').value=(!$('trials').checked && data.trackingStart) || data.mealHistory.reduce((d,r)=>r.day<d?r.day:d,data.today);
    $('to').value=data.today;
  } else if (unit!=='custom') {
    const anchor=step?$('from').value:($('period').dataset.anchor||data.today);
    [$('from').value,$('to').value]=bounds(anchor,unit,step);
    if (step) $('period').dataset.anchor=$('from').value;
  }
  render();
}
function sheet(title,...nodes) {
  $('detailsTitle').textContent=title;
  $('details').replaceChildren(...nodes);
  if (!$('sheet').open) $('sheet').showModal();
  $('sheet').scrollTop=0;
  $('close').focus();
}
function nutrientsText(values) {
  return Object.entries(nutrients).filter(([k])=>values[k]!=null).map(([k,v])=>v+': '+fmt(values[k])).join(' · ');
}
function inspect(r,back) {
  const details=el('details');
  details.append(el('summary','Record JSON'),el('pre',JSON.stringify(r,null,2)));
  const items=r.items.map(i=>{
    const p=el('p');
    p.append(el('strong',[i.name,i.amount].filter(Boolean).join(' · ')),el('br'),nutrientsText(i));
    return p;
  });
  sheet(r.title,...(back?[button('‹ Group',back)]:[]),
    el('div',[r.day,r.at.slice(11,16),r.kind,r.source,r.confidence && r.confidence+' confidence'].filter(Boolean).join(' · ')),
    el('p',nutrientsText(r.totals)),...items,el('p','Updated '+r.updated),details);
}
function drill(row) {
  if (!$('group').value) return inspect(row.records[0]);
  const links=row.records.map(r=>{
    const b=button(r.day+' · '+r.at.slice(11,16)+' · '+r.title+' · '+fmt(r.totals.kcal)+' kcal',()=>inspect(r,()=>drill(row)));
    b.className='record';
    return b;
  });
  sheet(row.label+' · '+row.count+' entries',...links);
}
function compare(a,b) {
  if (a[sort]==null || b[sort]==null) return Number(a[sort]==null)-Number(b[sort]==null);
  if (sort==='label' && $('group').value==='weekday') return direction*(weekdays.indexOf(a.label)-weekdays.indexOf(b.label));
  if (sort==='day') return direction*(a.day+a.time).localeCompare(b.day+b.time);
  return direction*(typeof a[sort]==='number'?a[sort]-b[sort]:String(a[sort]).localeCompare(String(b[sort])));
}
function render() {
  if (!data) return;
  const f=Object.fromEntries(fields.map(id=>[id,$(id).value]));
  f.start=data.trackingStart||'';
  f.trials=$('trials').checked;
  const unit=$('period').value;
  $('prev').disabled=unit==='all'||unit==='custom';
  $('next').disabled=$('prev').disabled || f.to>=data.today;
  const invalid=f.from && f.to && f.from>f.to;
  const filtered=invalid?[]:select(data.mealHistory,f);
  const summary=aggregate(filtered,f.agg);
  rows=groupRows(filtered,f.group,f.agg);
  const title=f.group==='week'?'Week of':$('group').selectedOptions[0].text;
  columns=f.group?{label:title,count:'Entries',days:'Days'}:{label:'Meal',day:'Date',time:'Time',kind:'Kind'};
  for (const [key,name] of Object.entries(nutrients)) if (shown.has(key)) columns[key]=name;
  if (!f.group) Object.assign(columns,{confidence:'Confidence',source:'Source'});
  if (!(sort in columns)) sort='label';
  rows.sort(compare);
  $('count').textContent=invalid?'Start date must be before or equal to end date.':
    !filtered.length?'No matching meals. Change the dates or filters.':
    summary.count+' '+(summary.count===1?'entry':'entries')+' · '+summary.days+' logged '+(summary.days===1?'day':'days')+
    (f.group?' · '+rows.length+' groups':'')+(f.start&&!f.trials?' · Tracking since '+f.start:'');
  $('csv').disabled=!rows.length;
  const head=el('tr');
  function cell(tag,k) {
    const c=el(tag);
    if (k in nutrients || k==='count' || k==='days') c.className='num';
    return c;
  }
  for (const [k,label] of Object.entries(columns)) {
    const th=cell('th',k);
    th.scope='col';
    if (sort===k) th.setAttribute('aria-sort',direction===1?'ascending':'descending');
    th.append(button(label+(sort===k?(direction===1?' ↑':' ↓'):''),()=>{
      direction=sort===k?-direction:1; sort=k; render();
      document.querySelector('th[aria-sort] button').focus();
    }));
    head.append(th);
  }
  document.querySelector('thead').replaceChildren(head);
  function line(row,footer=false) {
    const tr=el('tr');
    for (const k of Object.keys(columns)) {
      const c=cell('td',k);
      if (k==='label' && !footer) c.append(button(row.label,()=>drill(row)));
      else c.textContent=footer && !(k in row)?'':fmt(row[k]);
      tr.append(c);
    }
    if (!footer) tr.onclick=e=>{if (!e.target.closest('button') && !window.getSelection().toString()) drill(row)};
    return tr;
  }
  document.querySelector('tbody').replaceChildren(...rows.map(row=>line(row)));
  document.querySelector('tfoot').replaceChildren(...(rows.length?[line({...summary,label:$('agg').selectedOptions[0].text},true)]:[]));
  $('grid').scrollTop=0;
}
$('cols').onclick=()=>{
  const controls=Object.entries(nutrients).map(([key,name])=>{
    const label=el('label'), box=el('input');
    box.type='checkbox'; box.checked=shown.has(key);
    box.onchange=()=>{if (box.checked) shown.add(key);else shown.delete(key);render()};
    label.append(box,name);
    return label;
  });
  sheet('Nutrient columns',...controls);
};
$('close').onclick=()=>$('sheet').close();
$('refresh').onclick=refresh;
$('csv').onclick=()=>{
  const url=URL.createObjectURL(new Blob([csv(rows,columns)],{type:'text/csv;charset=utf-8'}));
  const a=el('a'); a.href=url; a.download='meals-'+($('group').value||'entries')+'.csv'; a.click();
  setTimeout(()=>URL.revokeObjectURL(url),10000);
};
$('prev').onclick=()=>range($('period').value,-1);
$('next').onclick=()=>range($('period').value,1);
$('today').onclick=()=>{if(data){$('period').dataset.anchor=data.today;range('day')}};
$('period').onchange=()=>{if($('period').value==='all') delete $('period').dataset.anchor;range($('period').value)};
$('trials').onchange=()=>range($('period').value);
for (const id of fields) $(id).oninput=()=>{
  if (id==='from'||id==='to') {
    $('period').value='custom';
    $('period').dataset.anchor=$('from').value;
  }
  if (id==='group') { sort=$('group').value?'label':'day';direction=$('group').value==='weekday'?1:-1; }
  render();
};
$('reset').onclick=()=>{
  for (const id of fields) {
    if ($(id).tagName==='SELECT') $(id).selectedIndex=0;
    else $(id).value='';
  }
  shown=new Set(defaults);sort='day';direction=-1;
  $('trials').checked=false;
  delete $('period').dataset.anchor;
  range('all');
};
document.addEventListener('keydown',e=>{
  if (e.key==='/' && !$('sheet').open && !e.target.closest('input,select,textarea')) {
    e.preventDefault(); $('search').focus();
  }
});
refresh();
setInterval(refresh,60000);
