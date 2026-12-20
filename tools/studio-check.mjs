import assert from 'node:assert/strict'
import { readFileSync, existsSync } from 'node:fs'
import { runInNewContext } from 'node:vm'

const read = path => readFileSync(new URL('../ios/' + path, import.meta.url), 'utf8')
const theme = read('Near/StudioTheme.swift')
assert.match(theme, /\?\? \.near/)
assert.match(theme, /Live2DView\(character: \.big, settings: stageRole/)
const model = JSON.parse(read('Resources/web/models/big/model.model3.json'))
for (const file of [model.FileReferences.Moc, ...model.FileReferences.Textures]) {
  assert.ok(existsSync(new URL('../ios/Resources/web/models/big/' + file, import.meta.url)), file)
}
const font = read('Near/Info.plist').match(/<string>(StudioFonts\/[^<]+\.ttf)<\/string>/)[1]
const data = readFileSync(new URL('../ios/Resources/' + font, import.meta.url))
assert.match(read('project.yml'), /path: Resources\/StudioFonts\s+type: folder\s+buildPhase: resources/)
const name = theme.match(/\.custom\("([^"]+)"/)[1]
assert.ok(data.includes(Buffer.from(name, 'utf16le').swap16()), 'PostScript name')
const chat = read('Near/ChatView.swift')
assert.match(chat, /return Self\.plainRows\(store\.items\.filter/)
assert.match(chat, /if m\.origin == \.local \{\s+Text\(m\.createdAt, style: \.time\)/)

// Exercise the actual injected JavaScript in a tiny DOM with a deterministic clock.
const source = read('Near/NearBrowser.swift')
const start = source.indexOf('var ptr = null;')
assert.ok(start >= 0)
const window = {}
const timers = new Map()
const element = () => ({ style: {}, setAttribute() {}, appendChild(child) { this.firstChild = child } })
const document = { body: element(), createElement: element }
runInNewContext(source.slice(start, source.indexOf('})();', start)), {
  window, document,
  setTimeout(fn, ms) { timers.set(ms, fn); return ms },
  clearTimeout(id) { timers.delete(id) }
})
window.__nearPointer(30, 40, false)
const cursor = document.body.firstChild
assert.equal(cursor.style.left, '16px')
window.__nearRetroPointer = true
window.__nearPointer(30, 40, true)
assert.equal(cursor.style.left, '30px')
assert.equal(cursor.style.top, '40px')
assert.equal(cursor.firstChild.style.background, '#f5c7dc')
assert.match(cursor.style.transform, /scale\(\.72\)/)
timers.get(160)()
assert.match(cursor.style.transform, /scale\(1\)/)
assert.equal(cursor.firstChild.style.background, '#fffcf9')
window.__nearPointer(0, 0, true)
window.__nearPointer(10, 10, false)
assert.ok(!timers.has(160))
window.__nearRetroPointer = false
window.__nearPointer(50, 20, false)
assert.equal(cursor.firstChild.style.display, 'none')
assert.equal(cursor.style.clipPath, 'none')
timers.get(1600)()
assert.equal(cursor.style.opacity, '0')
console.log('Studio resources, timeline and cursor checks passed')
