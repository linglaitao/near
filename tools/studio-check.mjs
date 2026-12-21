import assert from 'node:assert/strict'
import { readFileSync, existsSync } from 'node:fs'
import { runInNewContext } from 'node:vm'

const read = path => readFileSync(new URL('../ios/' + path, import.meta.url), 'utf8')
const theme = read('Near/StudioTheme.swift')
assert.match(theme, /\?\? \.near/)
assert.ok(theme.includes('StudioCast(activity: castActivity)'))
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
const composer = chat.slice(chat.indexOf('private var composer:'), chat.indexOf('private var plusSheet:'))
assert.match(composer, /let hidden = !studioTheme && store\.chromeHidden/)
assert.match(composer, /attachmentStrip[\s\S]*inputBar/)
const plusSheet = chat.slice(chat.indexOf('private var plusSheet:'), chat.indexOf('private func sheetTile('))
assert.match(composer, /showPlus = true/)
assert.doesNotMatch(composer, /studioAttachmentButton|show(Photo|File)Picker/)
const menu = plusSheet.replace(/\s+/g, ' ')
assert.ok(menu.includes('sheetTile(icon: Icon.photo, name: "照片") { showPlus = false DispatchQueue.main.async { showPhotoPicker = true }'))
assert.ok(menu.includes('sheetTile(icon: Icon.file, name: "文件") { showPlus = false DispatchQueue.main.async { showFilePicker = true }'))
assert.match(chat, /desktopOnly = isLandscape && studioTheme/)
assert.match(chat, /if desktopOnly \{\s+Spacer\(minLength: 0\)/)
assert.match(chat, /if !isLandscape \|\| !studioTheme \{ composer \}/)
assert.match(read('Near/Info.plist'), /UIInterfaceOrientationLandscapeLeft[\s\S]*UIInterfaceOrientationLandscapeRight[\s\S]*UIInterfaceOrientationPortrait/)
assert.match(chat, /\.photosPicker\(isPresented: \$showPhotoPicker, selection: \$photoItem/)
assert.match(chat, /\.fileImporter\(\s*isPresented: \$showFilePicker,[\s\S]*handleFileResult\(result\)/)
assert.match(composer, /let hasDraft = [^\n]+\s*\|\| !attachments\.isEmpty \|\| !store\.pendingImages\.isEmpty/)
assert.match(composer, /if hasDraft \{ sendWithAttachments\(\) \} else \{ store\.cancel\(\) \}/)
assert.match(composer, /ForEach\(attachments\)[\s\S]*Image\(uiImage: img\)[\s\S]*Text\(a\.name\)[\s\S]*attachments\.removeAll/)
assert.match(composer, /store\.pendingImages = pics\.compactMap[\s\S]*docs\.map \{ \$0\.promptBlock \}[\s\S]*store\.send\(\)/)
console.log('Studio plus menu, attachment preview and shared send path passed')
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

const events = []
class TestEvent {
  constructor(type, options) { this.type = type; Object.assign(this, options) }
}
class Input {
  focus() { this.focused = true }
  getBoundingClientRect() { return { left: 90, top: this.focused ? 60 : 160, width: 40, height: 20 } }
  dispatchEvent(event) { events.push(event) }
}
const field = new Input()
const page = {
  visualViewport: { offsetLeft: 10, offsetTop: 20, width: 200, height: 200 },
  __nearPointer() { throw Error('duplicate DOM pointer') }
}
runInNewContext(source.slice(source.indexOf('function targetPoint'), start), {
  window: page, document: { querySelector: selector => selector.includes('"1"') ? field : null },
  PointerEvent: TestEvent, MouseEvent: TestEvent, Event: TestEvent,
  HTMLInputElement: Input, HTMLTextAreaElement: class {}
})
assert.deepEqual({ ...page.__nearClick(1, true) }, { ok: true, px: 0.5, py: 0.75 })
assert.deepEqual([events.at(-1).clientX, events.at(-1).clientY], [110, 170])
assert.deepEqual({ ...page.__nearType(1, '测试', true) }, { ok: true, px: 0.5, py: 0.25 })
assert.equal(field.value, '测试')
assert.equal(page.__nearClick(2, true).ok, false)
assert.match(source, /showPointer\(d, pressed: true\)/)
assert.match(source, /showPointer\(d, pressed: false\)/)
const surface = read('Near/NearBrowserWebView.swift')
assert.match(surface, /StudioPointer\(sample: browser.pointerSample, scale: previewScale\)/)
assert.match(surface, /\.allowsHitTesting\(false\)\.accessibilityHidden\(true\)/)
console.log('Studio native click and input coordinates passed')

const palette = Object.fromEntries([...theme.matchAll(/static let (\w+) = Color\(hex: 0x([A-F0-9]{6})\)/g)]
  .map(([, key, hex]) => [key, hex]))
function luminance(name) {
  const rgb = palette[name].match(/../g).map(v => parseInt(v, 16) / 255)
    .map(c => c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4)
  return rgb[0] * 0.2126 + rgb[1] * 0.7152 + rgb[2] * 0.0722
}
for (const [name, hex] of Object.entries({edge:'4D23CD', rim:'90F4E4', title:'F0D1F1', ink:'1403A6', mine:'4CF653', ocean:'CDECFD', paper:'FDF8FD'})) {
  assert.equal(palette[name], hex)
}
const cast = read('Near/StudioCast.swift')
assert.ok(cast.includes('private static let portrait'))
assert.ok(cast.includes('CGImageSourceCreateImageAtIndex(source, 0, nil)'))
assert.match(cast, /scene == \.active && !reduceMotion/)
assert.match(cast, /defer \{ frame = nil \}\s+for index in 0\.\.<CGImageSourceGetCount\(source\)/)
assert.match(cast, /case \.idle: return previous == \.thinking \|\| previous == \.working \? \.wave : nil/)
assert.doesNotMatch(cast.slice(cast.indexOf('func runPlayback')), /\.wave|\.raiseHand|\.explain/)
assert.match(cast, /try await playOnce\(next == \.idle .* subtle : \.blink\)/)
assert.ok(cast.includes('forResource: "Kangelidle"'))
const poses = [...cast.matchAll(/case \w+ = "([^"]+)"/g)].map(match => match[1])
assert.equal(new Set(poses).size, 9)
for (const pose of poses) {
  const data = readFileSync(new URL('../ios/Resources/StudioCast/' + pose + '.gif', import.meta.url))
  assert.equal(data.subarray(0,3).toString(), 'GIF')
  assert.equal(data.readUInt16LE(6),348)
  assert.equal(data.readUInt16LE(8),227)
}
assert.match(read('project.yml'), /path: Resources\/StudioCast\s+type: folder\s+buildPhase: resources/)
for (const label of ['任务管理器','JINE','浏览器','会话','直播']) assert.ok(chat.includes('shortcut("' + label + '"'))
assert.ok(read('Near/RootView.swift').includes('Text("开始")'))
assert.ok(theme.includes('0xC0C0C0') && theme.includes('resolveSymbol(id: 1)'))
assert.match(chat, /StudioBubble\(mine: m\.role == \.me\)/)
assert.match(theme, /EdgeInsets\(top: 7, leading: 7, bottom: 7, trailing: 7\)/)
for (const bg of ['paper', 'inset', 'raised', 'accent', 'ocean', 'mine', 'title']) {
  for (const fg of ['ink','edge']) {
    const ratio = (luminance(bg) + 0.05) / (luminance(fg) + 0.05)
    assert.ok(ratio >= 4.5, fg + '/' + bg + ' contrast ' + ratio)
  }
}
assert.match(theme, /Button \{ minimized = true \}/)
assert.match(theme, /Button \{ minimized = false \}/)
assert.ok(chat.includes('if studioTheme && showJobsSheet'))
for (const action of ['最小化聊天', '最大化聊天', '关闭聊天窗口', '恢复 JINE']) assert.ok(chat.includes(action))
assert.ok(read('Near/Theme.swift').includes('if studio { return Path(bounds) }'))
console.log('Studio contrast and window controls passed')

const projection = theme.slice(theme.indexOf('struct StudioProjection:'), theme.indexOf('struct ThemeSettingsPage:'))
assert.match(read('Near/RootView.swift'), /\.overlayPreferenceValue\(StudioDock.self\)/)
assert.match(projection, /coordinateSpace: \.global/)
assert.match(projection, /bounds.width - pane.width/)
assert.match(projection, /bounds.height - pane.height/)
assert.match(projection, /scaleEffect\(scale, anchor: \.topLeading\)/)
assert.equal(theme.match(/NearBrowserSurface\(/g)?.length, 1)
assert.match(projection, /NearBrowserSurface\(previewScale: scale\)/)
assert.match(projection, /if floating \{ resizeHandles\(base: base, bounds: bounds\)/)
assert.match(projection, /\.updating\(\$resize\)/)
assert.match(projection, /customSize = end.size/)
assert.match(projection, /!minimized && !expanded/)
assert.match(projection, /StudioWindow\(animateOpening: false\)/)
assert.equal(chat.match(/guard !studioTheme else \{ return \}\s+bridge\.gaze/g)?.length, 3)
console.log('Studio floating browser checks passed')

for (const [name, width, height] of [['Room', 348, 227], ['Ame', 28, 29]]) {
  const png = readFileSync(new URL('../ios/Resources/StudioCast/' + name + '.png', import.meta.url))
  assert.equal(png.subarray(1, 4).toString(), 'PNG')
  assert.deepEqual([png.readUInt32BE(16), png.readUInt32BE(20)], [width, height])
  assert.ok(theme.includes('load("' + name + '")'))
}
assert.match(theme, /\.padding\(2\).background\(StudioPalette.edge\)\s+\.padding\(4\).background\(StudioPalette.rim\)\s+\.padding\(2\).background\(StudioPalette.edge\)/)
assert.match(theme, /frame\(width: 16, height: 16\)/)
assert.match(theme, /closed = true/)
assert.match(chat, /Button \{ stageClosed = false \}/)
console.log('Studio pixel art, borders and restore action passed')
