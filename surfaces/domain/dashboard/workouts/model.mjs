export const icons = {
  swimming:'🏊', cycling:'🚴', running:'🏃', walking:'🚶', hiking:'🥾', rowing:'🚣', paddling:'🛶',
  'strength training':'🏋️', 'functional strength training':'🏋️', tennis:'🎾', soccer:'⚽', basketball:'🏀',
  yoga:'🧘', pilates:'🧘', golf:'⛳', dance:'💃', boxing:'🥊', kickboxing:'🥊', 'martial arts':'🥋',
  skating:'⛸️', 'downhill skiing':'⛷️', 'cross-country skiing':'🎿', snowboarding:'🏂', wheelchair:'🦽',
  climbing:'🧗', 'stair climbing':'🪜', 'high intensity interval training':'⚡', 'core training':'🤸',
  'cross training':'🔄', 'mixed cardio':'💓', cooldown:'🧊', flexibility:'🤸', elliptical:'👟',
};
export const unit = sport => sport === 'swimming' ? 'yd' : 'mi';
export const convert = (meters, sport) => meters / (sport === 'swimming' ? 0.9144 : 1609.344);
export const tone = bpm => !bpm ? 'muted' : bpm < 110 ? 'cool' : bpm < 140 ? 'mid' : bpm < 160 ? 'warm' : 'hot';
export const elapsed = w => w.elapsedSeconds ?? w.durationSeconds;
export const dayAt = (day, offset) => new Date(Date.parse(day) + offset * 86400000).toISOString().slice(0,10);

export function fortnight(workouts, end) {
  const days = Array.from({length:14}, (_, i) => ({day:dayAt(end,i-13), sports:[], seconds:0}));
  for (const w of workouts) {
    const row = days.find(d => d.day === w.day);
    if (!row) continue;
    row.sports.push(w.sport);
    if (w.durationSeconds == null || row.seconds == null) row.seconds = null;
    else row.seconds += w.durationSeconds;
  }
  return days;
}
