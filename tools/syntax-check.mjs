import { readFileSync } from 'node:fs';
const h = readFileSync('ios/Resources/web/viz-lab.html', 'utf8');
const re = /<script[^>]*>([\s\S]*?)<\/script>/g;
let m, i = 0, bad = 0;
while ((m = re.exec(h))) {
  i++;
  const code = m[1];
  if (!code.trim()) continue;
  try { new Function(code); } catch (e) { bad++; console.log('script#' + i + ' 语法错: ' + e.message); }
}
console.log('script 块 ' + i + ' 个，语法错 ' + bad + ' 个');
