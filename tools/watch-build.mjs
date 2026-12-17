// 盯构建 + 失败时**一定**把编译错误抠出来。
//
// finish-build.ps1 那条在失败时拿不到 step logUrl（它读 buildActions 的
// subactions，而实际 logUrl 在外层），所以它只能报「编过了/挂了」，
// 报不出「哪一行错了」。这里补上：轮询 → 没完成就等 → 失败就把
// error: 行全抠出来。
//
// 用法：node tools/watch-build.mjs <buildId>
import { readFileSync, writeFileSync } from 'node:fs';
import { execFileSync } from 'node:child_process';

const id = process.argv[2];
if (!id) { console.log('用法：node tools/watch-build.mjs <buildId>'); process.exit(2); }
// token 在 workspace 根（near-repo 的上一级），不在 near-repo 里
const token = readFileSync('../.codemagic.token', 'utf8').trim();

// **先直连，直连失败再走代理。**
//
// 主人说「高峰期梯子特别卡」—— 代理一抽风就是：
//   curl: (35) schannel: failed to receive handshake, SSL/TLS connection failed
// 一轮 20 次轮询连着失败，脚本最后打印「没抠到 error: 行」，
// 看着像构建挂了，其实压根没问到。
//
// api.codemagic.io 直连是通的（实测），所以默认 --noproxy，
// 省掉那层本来就不需要的代理；直连真不行了再退回 7897
function api(path) {
  const base = ['-sS', '-m', '90',
    '-H', 'x-auth-token: ' + token,
    'https://api.codemagic.io' + path];
  try {
    return execFileSync('curl.exe', ['--noproxy', '*', ...base],
      { encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 });
  } catch (e) {
    // 直连失败 → 走代理再试一次
    return execFileSync('curl.exe', ['-x', 'http://127.0.0.1:7897', ...base],
      { encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 });
  }
}

const sleep = (ms) => new Promise((s) => setTimeout(s, ms));

let last = '';
let build = null;
// **排队 + 构建一共能到 90 分钟，上限得给到 2 小时。**
//
// 实测数字（12-14 夜这一串）：
//   · 排队 50~60 分钟才开始（梯子高峰，Codemagic 队列跟着慢）
//   · 排队到 building 约 1 分钟，building 到 failed/publishing 约 20~25 分钟
// 原来是 60 次（15 分钟）、后来 160 次（40 分钟）—— 都还在排队就退出了，
// 输出「status -> waiting / 没抠到 error: 行」，看着像构建挂了，
// 其实脚本先放弃。480 × 15 秒 = 2 小时，够盖住排队 + 编译 + 打包
for (let i = 0; i < 480; i++) {
  try {
    build = JSON.parse(api('/builds/' + id)).build;
  } catch (e) {
    console.log('poll 失败：' + String(e).slice(0, 120));
    await sleep(20000);
    continue;
  }
  if (build.status !== last) { console.log('status -> ' + build.status); last = build.status; }
  if (['finished', 'failed', 'canceled', 'timeout'].includes(build.status)) break;
  await sleep(15000);
}

if (!build) { console.log('拿不到 build'); process.exit(2); }

if (build.status === 'finished') {
  const ipa = (build.artefacts || []).find((a) => a.name.endsWith('.ipa'));
  if (!ipa) { console.log('构建完成但没有 ipa'); process.exit(1); }
  console.log(`OK  ${ipa.name}  ${(ipa.size / 1048576).toFixed(2)} MB`);
  // **路径必须是绝对的。** 原来是相对 `near-repo/…`，而这个脚本自己就在
  // `near-repo/tools/` 里跑 —— 加上 `-o` 传相对路径，curl 会解析成
  // `near-repo/near-repo/…`（父目录不存在）→ `curl: (23) client returned
  // ERROR on write`。这个错我每次都靠手动重下绕，今天索性改掉
  const out = new URL('../' + ipa.name, import.meta.url).pathname
    .replace(/^\/([A-Za-z]:)/, '$1');
  execFileSync('curl.exe', ['-sSL', '-x', 'http://127.0.0.1:7897', '--retry', '5',
    '--retry-all-errors', '-m', '1200', '-H', 'x-auth-token: ' + token,
    '-o', out, ipa.url], { encoding: 'utf8', maxBuffer: 8 * 1024 * 1024 });
  console.log('已落盘 ' + out);

  // **打完就发主人 TG。** 主人 2026-12-17 加的规矩：
  // 「以后每次打包完都发我 tg 上，如果 bot 发不了就发我的收藏里」。
  // 脚本自己先试 bot（sendDocument，上限 50MB），不行就落收藏夹（Saved Messages）。
  // 失败不许拦着收工 —— 只打一行日志。
  try {
    const py = process.env.NEAR_PY || (process.env.USERPROFILE + '\\.dsh\\dsh-runtimes\\dsh-primary-runtime\\dependencies\\python\\python.exe');
    const text = [
      'near 新包 · ' + ipa.name,
      (ipa.size / 1048576).toFixed(2) + ' MB',
      'commit ' + ((build.commit && build.commit.hash) || '').slice(0, 7),
      'build ' + (build.index != null ? build.index : id),
    ].join(' · ');
    const r = execFileSync(py, ['tools/push_ipa_tg.py', out, text], { encoding: 'utf8', timeout: 600000 });
    console.log(r.trim().split('\n').slice(-2).join('  '));
  } catch (e) {
    console.log('TG 推送失败（不影响包）：' + String(e).slice(0, 160));
  }
  process.exit(0);
}

// **失败：把每个非 success 步骤的 logUrl 都拉一遍，抠 error:**
console.log('BUILD ' + build.status);
let found = 0;
for (const a of build.buildActions || []) {
  if (a.status === 'success' || a.status === 'skipped') continue;
  // logUrl 在外层；有些版本在 subactions 里
  const urls = [a.logUrl, ...(a.subactions || []).map((s) => s.logUrl)].filter(Boolean);
  for (const u of urls) {
    try {
      // **日志先落盘再读。** `execFileSync` 的 maxBuffer 装不下编译日志
      // （几十 MB），会抛 `curl: (23) client returned ERROR on write`。
      const tmp = '.build-step.log';
      // **别传 `encoding`。** 带 `-o` 落盘时再要 utf8 输出，Node 会把 stdout
      // 当流去接、curl 直接报 `(23) client returned ERROR on write`
      execFileSync('curl.exe', ['-sS', '-x', 'http://127.0.0.1:7897',
        '-m', '180', '-H', 'x-auth-token: ' + token, '-o', tmp, u],
        { stdio: 'ignore' });
      const log = readFileSync(tmp, 'utf8');
      const errs = log.split('\n')
        .filter((l) => /error:/.test(l) && !/^\s*\|/.test(l))
        .map((l) => l.trim());
      if (errs.length) {
        found += errs.length;
        console.log(`\n=== ${a.name} ===`);
        for (const e of [...new Set(errs)]) console.log(e);
      }
    } catch (e) {
      console.log(`（拉 ${a.name} 日志失败：${String(e).slice(0, 80)}）`);
    }
  }
}
console.log(found ? `\n共 ${found} 条 error` : '\n没抠到 error: 行（可能不是编译错）');
process.exit(1);
