// 验 ipa 里的 Info.plist（binary plist）。
//
// 为什么要这一步：构建成功 ≠ 包是对的。今晚改了 Info.plist（本地网络文案换英语、
// 加相册写入说明），又依赖 `__BUILD_COMMIT__` 被注入成短 hash ——
// 这两件事只有拆包能证。以前栽过「编了、装上的却是上一版」。
//
// **plist 自己从 ipa 里取**，不依赖别人先落一个临时文件
// （第一版就是这样，清掉临时文件之后这条检查自己废了）
import { readFileSync, existsSync } from 'node:fs';
import { execFileSync } from 'node:child_process';

const IPA = 'Near-unsigned.ipa';
if (!existsSync(IPA)) {
  console.log('没有 ' + IPA);
  process.exit(2);
}

// 系统自带的 tar 在 Windows 10+ 能解 zip；解不出就用 bsdtar 那条
let buf = null;
try {
  buf = execFileSync('tar', ['-xOf', IPA, 'Payload/Near.app/Info.plist'],
                     { maxBuffer: 8 * 1024 * 1024 });
} catch {
  try {
    // PowerShell 兜底：用 .NET 的 ZipFile
    const ps = `Add-Type -AssemblyName System.IO.Compression.FileSystem; `
      + `$z=[System.IO.Compression.ZipFile]::OpenRead((Get-Item '${IPA}').FullName); `
      + `$e=$z.Entries|Where-Object{$_.FullName -eq 'Payload/Near.app/Info.plist'}; `
      + `$ms=New-Object System.IO.MemoryStream; $e.Open().CopyTo($ms); `
      + `[Convert]::ToBase64String($ms.ToArray()); $z.Dispose()`;
    const b64 = execFileSync('powershell.exe', ['-NoProfile', '-Command', ps],
                             { encoding: 'utf8', maxBuffer: 8 * 1024 * 1024 }).trim();
    buf = Buffer.from(b64, 'base64');
  } catch (e) {
    console.log('取不出 Info.plist：' + String(e).slice(0, 120));
    process.exit(2);
  }
}
console.log('plist 格式:', buf.subarray(0, 8).toString('latin1') === 'bplist00' ? 'binary' : 'xml');

// binary plist 里字符串是 UTF-16BE（或 ASCII）。两种编码都试一遍
function has(str) {
  if (buf.includes(Buffer.from(str, 'utf8'))) return true;
  const le = Buffer.from(str, 'utf16le');
  const be = Buffer.alloc(le.length);
  for (let i = 0; i < le.length; i += 2) {
    be[i] = le[i + 1];
    be[i + 1] = le[i];
  }
  return buf.includes(be);
}

const must = [
  ['NearBuildCommit', 'commit 键'],
  ['CFBundleDisplayName', '应用名键'],
  ['NSCalendarsUsageDescription', '日历权限说明'],
  ['NSRemindersUsageDescription', '提醒事项说明'],
  ['NSLocationWhenInUseUsageDescription', '定位说明'],
  ['NSPhotoLibraryUsageDescription', '相册读取说明'],
  ['NSPhotoLibraryAddUsageDescription', '相册写入说明（今晚加的）'],
  ['NSLocalNetworkUsageDescription', '本地网络说明'],
  ['NSAppleMusicUsageDescription', '音乐库说明'],
];
const mustNot = [
  ['__DS_KEY__', 'key 占位符没被替换'],
  ['__BUILD_COMMIT__', 'commit 占位符没被替换'],
];

let ok = true;
for (const [s, label] of must) {
  const hit = has(s);
  console.log((hit ? 'PASS ' : 'FAIL ') + label + ' [' + s + ']');
  if (!hit) ok = false;
}
for (const [s, label] of mustNot) {
  const hit = has(s);
  console.log((hit ? 'FAIL ' : 'PASS ') + label + ' [' + s + ']');
  if (hit) ok = false;
}

// commit 必须是**当前 HEAD**（短 hash）。
// 上一版写死了 `55ab2ac` —— 后来提交就永远对不上，报了个假 FAIL。
// 判据要跟着仓库走，不能钉死一个历史值
import { execFileSync as execGit } from 'node:child_process';
const GIT = 'C:/Users/Administrator/Documents/deepseek-harness/default-workspace/tools/git/cmd/git.exe';
let head = '';
try {
  head = execGit(GIT, ['rev-parse', '--short=7', 'HEAD'], { encoding: 'utf8' }).trim();
} catch { /* 没 git 就跳过这条 */ }
if (head) {
  const isHead = has(head);
  console.log((isHead ? 'PASS ' : 'FAIL ') + `commit 是当前 HEAD [${head}]`);
  if (!isHead) ok = false;
} else {
  console.log('SKIP 拿不到 HEAD（没 git）');
}

console.log(ok ? '\n包内容对得上' : '\n包内容不对');
process.exit(ok ? 0 : 1);
