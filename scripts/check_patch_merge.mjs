// 在 Node 里把 NearMCPPatch.ensure 的合并逻辑照抄一遍，验两种输入
// （新建 / 已有用户条目 / 已有我们的块换端口）都没把别的条目吃掉。
// 逻辑与 ios/Near/NearMCPPatch.swift 一一对应，改一边要改另一边。
import { strict as assert } from 'node:assert';

const BEGIN = '# >>> near-local mcp (near app managed) >>>';
const END = '# <<< near-local mcp <<<';

const block = (port) => [
  BEGIN,
  '- insert:',
  '    - id: mcp-near-local',
  "      name: '@deepseek-ai/dsh-mcp-client'",
  '      config:',
  '        serverName: near-local',
  '        transport: streamable-http',
  `        url: http://127.0.0.1:${port}/mcp`,
  END,
].join('\n');

function ensure(old, port) {
  const want = block(port);
  let next;
  const ia = old.indexOf(BEGIN);
  const ib = ia >= 0 ? old.indexOf(END, ia) : -1;
  if (ia >= 0 && ib >= 0) {
    next = old.slice(0, ia) + want + old.slice(ib + END.length);
  } else {
    // 剥掉 # 注释再判空（引擎初始模板是 `[]` + 几行说明）
    const stripped = old.split('\n').filter((l) => !l.trim().startsWith('#')).join('\n').trim();
    if (stripped === '' || stripped === '[]') next = want + '\n';
    else next = (old.endsWith('\n') ? old : old + '\n') + want + '\n';
  }
  return next === old ? null : next;
}

// ① 空文件 → 只有我们的块
let out = ensure('', 47831);
assert.ok(out.includes(BEGIN) && out.includes('url: http://127.0.0.1:47831/mcp'));

// ② 只有 `[]` → 不能写成 `[]` + 块（语法错）
out = ensure('[]\n', 47831);
assert.ok(!out.trimStart().startsWith('[]'));
assert.ok(out.trimStart().startsWith(BEGIN));

// ②b 引擎模板（`[]` 带注释头）→ 不能把注释原样留着再接块（等价于 ②，语法错）
const tpl = "# Your patch layer for this dsh profile, applied after every bundle layer:\n" +
            "# a top-level YAML array of loader patch entries.\n[]\n";
out = ensure(tpl, 47831);
assert.ok(!out.includes('\n[]'), '模板里的 [] 必须被替掉，不能跟块并存');
assert.ok(out.trimStart().startsWith(BEGIN));

// ③ 已有用户条目 → 原样保留，只往末尾追
const user = "- id: my-other\n  name: foo\n";
out = ensure(user, 47831);
assert.ok(out.startsWith(user));
assert.ok(out.includes(BEGIN));

// ④ 已有我们的块、端口变了 → 只有那一块换
out = ensure(ensure(user, 47831), 47832);
assert.ok(out.startsWith(user));
assert.ok(out.includes('47832'));
assert.ok(!out.includes('47831'));

// ⑤ 重复调同端口 → 返回 null（不写盘）
assert.equal(ensure(ensure(user, 47831), 47831), null);

console.log('patch 合并逻辑 5 例通过');
