// Adapter for the iOS package backend. The root package comes from the selected
// local files. Dependency resolution, install policy, verification, transaction
// and publication stay with the engine's runProfileOperation.
import { createHash } from 'node:crypto';
import { lstat, readFile, readdir, realpath } from 'node:fs/promises';
import { join } from 'node:path';
import { crc32, gzip, gunzip, inflateRaw } from 'node:zlib';
import { promisify } from 'node:util';
import { packTar, unpackTar } from '../process/node_modules/modern-tar/dist/web/index.js';
import { parseRegistrySpec, registryError, secureUrl } from './registry.mjs';

const limit = 24 * 1024 * 1024;
const maxEntries = 4096;
const decode = new TextDecoder('utf-8', { fatal: true });
const requireValid = (ok, reason = 'ZIP 目录或文件数据损坏') => {
  if (!ok) throw registryError(reason);
};

// Ordinary ZIP32, stored or deflated. Parse names only from the central
// directory, never extract to a path supplied by an archive.
async function readZip(bytes, add, signal) {
  const u16 = n => bytes.readUInt16LE(n);
  const u32 = n => bytes.readUInt32LE(n);
  let end = bytes.length - 22;
  while (end >= Math.max(0, bytes.length - 65557) && u32(end) !== 0x06054b50) --end;
  requireValid(end >= Math.max(0, bytes.length - 65557) && end + 22 + u16(end + 20) === bytes.length);
  const count = u16(end + 10);
  let i = u32(end + 16);
  const table = i;
  requireValid(u32(end + 4) === 0 && u16(end + 8) === count && count <= maxEntries &&
    table + u32(end + 12) === end, '仅支持单卷 ZIP，最多 4096 项');
  let total = 0, compressed = 0;
  for (let j = 0; j < count; ++j) {
    signal?.throwIfAborted();
    requireValid(i + 46 <= end && u32(i) === 0x02014b50);
    const method = u16(i + 10), length = u32(i + 20), size = u32(i + 24);
    const type = u32(i + 38) >>> 28, pos = u32(i + 42), nameSize = u16(i + 28);
    const next = i + 46 + nameSize + u16(i + 30) + u16(i + 32);
    requireValid(next <= end && pos + 30 <= table && u32(pos) === 0x04034b50);
    const rawName = bytes.subarray(i + 46, i + 46 + nameSize);
    let name;
    try { name = decode.decode(rawName); }
    catch { throw registryError('ZIP 文件名不是 UTF-8，请用「文件」重新压缩'); }
    requireValid([0, 8].includes(method) && !(u16(i + 8) & 1) &&
      (type === 0 || type === (name.endsWith('/') ? 4 : 8)), '不支持加密、链接或特殊压缩格式');
    const begin = pos + 30 + u16(pos + 26) + u16(pos + 28);
    requireValid(begin + length <= table && u16(pos + 8) === method && u16(pos + 6) === u16(i + 8) &&
      rawName.equals(bytes.subarray(pos + 30, pos + 30 + u16(pos + 26))));
    total += size;
    compressed += length;
    requireValid(total <= limit && compressed <= limit, 'ZIP 展开前后均不能超过 24 MB');
    const raw = bytes.subarray(begin, begin + length);
    let data;
    try { data = method ? await promisify(inflateRaw)(raw, { maxOutputLength: Math.max(1, size) }) : raw; }
    catch { throw registryError('ZIP 解压失败，请检查文件是否完整'); }
    requireValid(data.length === size && crc32(data) === u32(i + 16), 'ZIP 文件校验失败');
    add(name, data);
    i = next;
  }
  requireValid(i === end);
}

async function readTgz(bytes, add, signal) {
  const raw = await promisify(gunzip)(bytes, { maxOutputLength: limit + maxEntries * 1024 });
  let count = 0, size = 0;
  const entries = await unpackTar(raw, { strict: true });
  for (const { header, data } of entries) {
    signal?.throwIfAborted();
    requireValid(++count <= maxEntries, '插件条目过多');
    requireValid(['file', 'directory'].includes(header.type) &&
      !Object.keys(header.pax ?? {}).some(k => k.startsWith('GNU.sparse.')), '不支持链接、设备和稀疏文件');
    const name = header.name.replace(/^(\.\/)+/, '');
    if (header.type === 'directory') {
      if (name && name !== '.') add(name.replace(/\/?$/, '/'));
      continue;
    }
    requireValid(Number.isSafeInteger(header.size) && header.size === (data?.length ?? 0) &&
      (size += header.size) <= limit, '归档长度无效或解压后超过 24 MB');
    add(name, data ?? new Uint8Array());
  }
}

async function filesAt(path, signal) {
  const files = new Map(), names = new Set();
  const add = (name, data) => {
    const parts = name.replace(/\/$/, '').split('/');
    requireValid(parts.length <= 40 && !/[\\:\x00-\x1f]/.test(name) &&
      parts.every(p => p && p !== '.' && p !== '..'), '插件路径无效');
    const key = name.normalize('NFC').toLowerCase();
    requireValid(!names.has(key), '插件含重复文件名');
    names.add(key);
    if (name.endsWith('/') || parts.includes('__MACOSX') || parts.at(-1) === '.DS_Store' ||
        parts.at(-1).startsWith('._')) return;
    files.set(name, data);
  };
  let count = 0, bytes = 0;
  async function visit(file, name, depth) {
    signal?.throwIfAborted();
    requireValid(++count <= maxEntries + 1 && depth <= 40, '插件文件过多或嵌套过深');
    const info = await lstat(file);
    if (info.isDirectory()) {
      for (const item of await readdir(file)) {
        await visit(join(file, item), name ? name + '/' + item : item, depth + 1);
      }
    } else {
      requireValid(info.isFile() && info.nlink === 1, '只支持普通文件和文件夹');
      bytes += info.size;
      requireValid(bytes <= limit, '插件不能超过 24 MB');
      const data = await readFile(file, { signal });
      requireValid(data.length === info.size, '读取时插件文件发生变化');
      if (depth === 0 && /\.(tgz|tar\.gz)$/i.test(path)) await readTgz(data, add, signal);
      else if (depth === 0) await readZip(data, add, signal);
      else add(name, data);
    }
  }
  requireValid(await realpath(path) === path, '导入目录不在引擎沙盒内');
  await visit(path, '', 0);
  if (files.has('package.json')) return files;
  // 文件提供商、GitHub 等可能带多层外壳或同级说明文件。只发布唯一包根下的文件。
  const roots = [...files.keys()]
    .filter(name => name.endsWith('/package.json') && !name.split('/').includes('node_modules'))
    .map(name => name.slice(0, -'package.json'.length))
    .sort((a, b) => a.length - b.length);
  requireValid(roots.length, '未找到 package.json，请选解压后包含插件清单的目录');
  const prefix = roots[0];
  requireValid(roots.every(root => root.startsWith(prefix)), '有多个插件目录，请解压后单独选择一个插件文件夹');
  return new Map([...files].filter(([name]) => name.startsWith(prefix))
    .map(([name, data]) => [name.slice(prefix.length), data]));
}

export async function localSource(profile, args, fetchImpl, signal) {
  const [action, path, ...flags] = args;
  let files;
  try { files = await filesAt(path, signal); }
  catch (error) {
    signal?.throwIfAborted();
    throw registryError((/\.(zip|tgz|tar\.gz)$/i.test(path) ? '读取或解压插件包失败' : '读取插件文件夹失败') +
      ' · ' + (error.syscall ? error.code : error.message));
  }
  const json = files.get('package.json');
  requireValid(json.length <= 1024 * 1024, 'package.json 过大');
  let manifest;
  try { manifest = JSON.parse(decode.decode(json)); }
  catch { throw registryError('package.json 必须是有效的 UTF-8 JSON 文件'); }
  requireValid(manifest && typeof manifest === 'object', 'package.json 内容无效');
  const { name, version } = manifest;
  requireValid(typeof name === 'string' && typeof version === 'string',
    'package.json 需要 name 和 version');
  // 与 PluginManager.bundleManifest / bundlePatchFiles 的实际入口保持一致。
  const patch = manifest.dsh?.bundle?.patch;
  const paths = typeof patch === 'string' ? [patch] : patch;
  requireValid(Array.isArray(paths) && paths.length > 0 && paths.every(p => typeof p === 'string' && p.trim()),
    '不是 DSH 插件，package.json 需要 dsh.bundle.patch 指向插件配置文件');
  for (const path of paths) {
    const file = path.replace(/^\.\//, '');
    requireValid(files.has(file), '找不到 dsh.bundle.patch 指定的文件：' + path);
  }
  const spec = name + '@' + version;
  requireValid(parseRegistrySpec(spec).name === name && /^\d+\.\d+\.\d+([-+][\w.+-]+)?$/.test(version),
    '插件名称或版本号无效');
  let current;
  try { current = JSON.parse(await readFile(join(profile, 'package.json'), 'utf8')); }
  catch (error) { throw registryError('读取引擎插件清单失败 · ' + (error.code ?? 'JSON 无效')); }
  requireValid(!Object.hasOwn(current.dependencies ?? {}, name), name + ' 已安装，无法覆盖现有插件');
  const entries = Array.from(files, ([file, data]) => ({
    header: { name: 'package/' + file, size: data.length, type: 'file' }, data,
  }));
  const bytes = await promisify(gzip)(await packTar(entries), { level: 1 });
  const digest = createHash('sha512').update(bytes).digest();
  // These two responses are private to this transaction. No loopback server,
  // profile registry change, upload, or external request for the local bundle.
  const registry = flags.find(f => /^--(?:config\.)?registry=/.test(f))?.replace(/^[^=]*=/, '');
  const base = secureUrl(registry ?? 'https://registry.npmjs.org').href.replace(/\/$/, '');
  const metadata = base + '/' + encodeURIComponent(name);
  const tarball = 'https://near-import.invalid/' + digest.toString('hex') + '.tgz';
  manifest.dist = { tarball, integrity: 'sha512-' + digest.toString('base64') };
  return {
    args: [action, spec, ...flags],
    async fetch(url, options) {
      options.signal?.throwIfAborted();
      if (url === metadata) return Response.json({ versions: { [version]: manifest } });
      if (url === tarball) return new Response(bytes);
      return fetchImpl(url, options);
    },
  };
}
