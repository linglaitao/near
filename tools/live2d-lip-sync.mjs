// 在仓库自带的 Cubism Core 和 moc3 上，直接运行网页里的口型参数写入逻辑。
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { setImmediate as nextTurn } from 'node:timers/promises'
import { fileURLToPath } from 'node:url'
import vm from 'node:vm'

const web = new URL('../ios/Resources/web/', import.meta.url)
const read = path => readFileSync(new URL(path, web))
const runtime = {
  console, Buffer, require: createRequire(import.meta.url), __dirname: fileURLToPath(web),
  module: { exports: {} }, process, setTimeout, clearTimeout
}
runtime.global = runtime
vm.runInNewContext(read('vendor/live2dcubismcore.min.js').toString(), runtime)
const sdk = runtime.Live2DCubismCore
const deadline = Date.now() + 5000
while (true) {
  try { if (sdk.Version.csmGetVersion()) break } catch {}
  assert.ok(Date.now() < deadline, 'Cubism 未初始化')
  await nextTurn()
}

const source = read('live2d.js').toString().replaceAll('\r\n', '\n')
function between(start, end) {
  const a = source.indexOf(start)
  const b = source.indexOf(end, a)
  assert.ok(a >= 0 && b > a, start)
  return source.slice(a, b)
}
const driver = new Function('core', 'mm', [
  '"use strict"; var HANDLES, CHEEK_IDS;',
  between('var lipIds =', '// 标准参数'),
  between('function cacheHandles()', 'var pose ='),
  between('lipIds = [];\n    try', '// 官方 motion3'),
  between('cacheHandles();', 'collectParams();'),
  'return {',
  between('tts: function', 'emotion: function'),
  'frame(now) { const t = now / 1000;',
  between('var sinceWord =', 'var nod ='),
  between('if (ttsTalking || mouthOpen', 'var now = performance.now()'),
  '}}'
].join('\n'))

for (const name of ['big/model', 'small/c_0120']) {
  const stem = 'models/' + name
  const ids = JSON.parse(read(stem + '.model3.json')).Groups.find(g => g.Name === 'LipSync').Ids
  const bytes = read(stem + '.moc3')
  const moc = sdk.Moc.fromArrayBuffer(bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength))
  const model = sdk.Model.fromMoc(moc)
  try {
    const p = model.parameters
    const index = p.ids.indexOf('ParamMouthOpenY')
    assert.ok(index >= 0)
    const js = driver({
      getParameterCount: () => p.count,
      getParameterIndex: id => p.ids.indexOf(id),
      setParameterValueByIndex: (i, v) => { p.values[i] = v }
    }, { lipSyncIds: ids })
    let time = 0
    function play(on, level, enabled = true) {
      js.tts(on, level, enabled)
      for (let frame = 0; frame < 16; frame++) {
        // 模拟 Cubism 每帧恢复动作基准值，再由应用写入。
        p.values[index] = 0
        js.frame(time += 16)
        model.update()
      }
      return p.values[index]
    }
    assert.equal(play(false, null), 0)
    const rest = model.drawables.vertexPositions.map(a => a.slice())
    const soft = play(true, 0.2)
    assert.ok(soft > 0 && soft < 0.3)
    assert.ok(play(true, 0.9) > soft)
    const moved = model.drawables.vertexPositions.filter((a, i) =>
      a.some((v, j) => Math.abs(v - rest[i][j]) > 0.0001)).length
    assert.ok(moved > 0)
    assert.ok(play(true, 0) < 0.01)
    assert.ok(play(true, null) > 0)
    assert.equal(play(false, null), 0)
    assert.equal(play(true, 1, false), 0)
    console.log('PASS', name, '口型电平、静音、直读、停止、关闭联动，变化部件', moved)
  } finally {
    model.release()
    moc._release()
  }
}
