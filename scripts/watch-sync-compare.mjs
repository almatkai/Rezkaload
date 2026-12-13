// Compares two sync.log files (Mac and Windows) from the same viewing:
//   node scripts/watch-sync-compare.mjs mac-sync.log windows-sync.log
// Lines are matched by the «комната» time; «разница» > 0 means the second device is behind the first.
import { readFile } from 'node:fs/promises';

const [first, second] = process.argv.slice(2);
if (!first || !second) { console.error('usage: node scripts/watch-sync-compare.mjs <sync.log A> <sync.log B>'); process.exit(1); }

export function parse(text) {
  const samples = new Map();
  for (const line of text.split('\n')) {
    const m = line.match(/^(\d{4}-\d\d-\d\d) .*?комната (\d\d:\d\d:\d\dZ)  фильм (\S+)  отставание ([+−])(\d+) мс/);
    // The room time has no date; the local date keeps two evenings apart (good enough away from midnight).
    if (m) samples.set(`${m[1]} ${m[2]}`, { film: m[3], lag: (m[4] === '−' ? -1 : 1) * Number(m[5]) });
  }
  return samples;
}
const a = parse(await readFile(first, 'utf8')), b = parse(await readFile(second, 'utf8'));
const rows = [...a.keys()].filter(key => b.has(key)).sort();
if (!rows.length) { console.log('Общих моментов нет: файлы от разных просмотров?'); process.exit(0); }
const sign = n => `${n >= 0 ? '+' : '−'}${Math.abs(n)}`.padStart(6);
console.log('комната              фильм (A)       A, мс   B, мс   разница (B − A), мс');
const diffs = [];
for (const key of rows) {
  const x = a.get(key), y = b.get(key), d = y.lag - x.lag;
  diffs.push(d);
  console.log(`${key}  ${x.film.padEnd(14)}${sign(x.lag)}  ${sign(y.lag)}  ${sign(d)}`);
}
const abs = diffs.map(Math.abs).sort((p, q) => p - q);
console.log(`\nМоментов: ${diffs.length}. Разница: средняя ${sign(Math.round(diffs.reduce((p, q) => p + q, 0) / diffs.length)).trim()} мс, ` +
  `медиана по модулю ${abs[abs.length >> 1]} мс, максимум ${abs.at(-1)} мс.`);
