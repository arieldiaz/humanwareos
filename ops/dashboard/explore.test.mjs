import test from 'node:test';
import assert from 'node:assert/strict';
import {aggregate,bounds,groupRows,select,csv} from '../../surfaces/domain/dashboard/explore/model.mjs';

const rows=['2026-03-07','2026-03-08','2026-03-08','2026-03-09'].map((day,i)=>({
  day,at:day+'T10:00',title:'Record '+i,kind:i===3?'drink':'meal',confidence:'high',
  totals:{kcal:i*100,...(i===3?{caffeineMg:40}:{})},items:[{name:i===2?'Toast':'Milk'}]
}));
test('Calendar boundaries: local Monday, DST, leap year, adjacent quarter and year',()=>{
  assert.deepEqual(bounds('2026-03-08','week'),['2026-03-02','2026-03-08']);
  assert.deepEqual(bounds('2026-03-09','week',-1),['2026-03-02','2026-03-08']);
  assert.deepEqual(bounds('2024-03-31','month',-1),['2024-02-01','2024-02-29']);
  assert.deepEqual(bounds('2026-11-21','quarter',1),['2027-01-01','2027-03-31']);
  assert.deepEqual(bounds('2027-01-01','year',-1),['2026-01-01','2026-12-31']);
});
test('Average by reporting day, not by entry; unknown is not zero',()=>{
  assert.equal(aggregate(rows,'avg').kcal,200);
  assert.equal(aggregate(rows,'entry').kcal,150);
  assert.equal(aggregate(rows,'avg').caffeineMg,40);
  const weeks=groupRows(rows,'week','sum');
  assert.deepEqual(weeks.map(r=>[r.label,r.count,r.days,r.kcal]),[['2026-03-02',3,2,300],['2026-03-09',1,1,300]]);
  assert.equal(weeks[0].caffeineMg,undefined);
  assert.equal(weeks[0].records[1],rows[1]);
  assert.equal(groupRows(rows,'quarter','sum')[0].label,'2026 Q1');
});
test('Filters intersect; trials opt in and missing metrics fail comparisons',()=>{
  const f={start:'2026-03-08',search:'',amount:''};
  assert.equal(select(rows,f).length,3);
  assert.equal(select(rows,{...f,trials:true}).length,4);
  assert.deepEqual(select(rows,{...f,search:'toast',kind:'meal',from:'2026-03-08',to:'2026-03-08',metric:'kcal',op:'gte',amount:'200'}),[rows[2]]);
  assert.equal(select(rows,{...f,metric:'caffeineMg',op:'lte',amount:'30'}).length,0);
});
test('CSV contains only selected columns, quotes text and neutralizes spreadsheet formulas',()=>{
  assert.equal(csv([{label:'  =X("a")',count:3,records:['omit']}],{label:'Meal',count:'Count'}),
    '"Meal","Count"\r\n"\'  =X(""a"")","3"\r\n');
});
