// 按行号区间替换（1-based，含首含尾），用来改大段。
// 用法：node tools/replace-range.mjs <file> <startLine> <endLine> <newTextFile>
import { readFileSync, writeFileSync } from 'node:fs';

const [, , file, startArg, endArg, textFile] = process.argv;
const start = Number(startArg);
const end = Number(endArg);
const lines = readFileSync(file, 'utf8').split('\n');
const fresh = readFileSync(textFile, 'utf8').replace(/\n$/, '').split('\n');

if (!(start >= 1 && end >= start && end <= lines.length)) {
  console.error('行号越界：' + start + '-' + end + ' / 共 ' + lines.length);
  process.exit(1);
}
const out = lines.slice(0, start - 1).concat(fresh, lines.slice(end));
writeFileSync(file, out.join('\n'));
console.log('替换 ' + start + '-' + end + ' 为 ' + fresh.length + ' 行；' + lines.length + ' → ' + out.length);
