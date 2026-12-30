import {test} from 'node:test';
import assert from 'node:assert/strict';
import {convert, elapsed, tone, fortnight, sportColor, splits} from '../../surfaces/domain/dashboard/workouts/model.mjs';

test('swims use yards, runs use miles, missing HR is not a low heart rate', () => {
  assert.equal(convert(91.44,'swimming'),100);
  assert.equal(convert(1609.344,'running'),1);
  assert.deepEqual([undefined,109,110,140,160].map(tone),['muted','cool','mid','warm','hot']);
});

test('elapsed includes pauses; local days add active minutes and keep multiple sports', () => {
  const swim = {sport:'swimming',day:'2026-12-31',durationSeconds:60,elapsedSeconds:90};
  const days = fortnight([swim,{...swim,sport:'running'},{sport:'rowing',day:'2027-01-01'}],'2027-01-01');
  assert.equal(elapsed(swim),90);
  assert.equal(days.length,14);
  assert.equal(days.at(-2).seconds,120);
  assert.deepEqual(days.at(-2).sessions.map(w=>w.sport),['swimming','running']);
  assert.equal(days.at(-1).seconds,null);
  assert.equal(days.at(-3).seconds,0);
});

test('the eight sports have distinct system tokens, and only known tokens reach CSS', () => {
  const sports = ['swimming','tennis','soccer','running','cycling','walking','rowing','strength training'];
  assert.equal(new Set(sports.map(sportColor)).size,8);
  assert.equal(sportColor('tennis'),'var(--data-6)');
  assert.equal(sportColor('constructor'),'var(--muted)');
});

test('every sample remains inspectable, including rest time without HR', () => {
  const rows = splits([[28,25,125],[36,25],[64,50,131]]);
  assert.deepEqual(rows.map(r=>[r.seconds,r.meters,r.bpm]),[[28,25,125],[8,0,undefined],[28,25,131]]);
});
