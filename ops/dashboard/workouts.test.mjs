import {test} from 'node:test';
import assert from 'node:assert/strict';
import {convert, elapsed, tone, fortnight} from '../../surfaces/domain/dashboard/workouts/model.mjs';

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
  assert.deepEqual(days.at(-2),{day:'2026-12-31',sports:['swimming','running'],seconds:120});
  assert.equal(days.at(-1).seconds,null);
  assert.equal(days.at(-3).seconds,0);
});
