// 本地回归只覆盖跟随决策与几何边界。SwiftUI 插值、手势与系统键盘仍需在设备上验收。
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'

const swift = name => readFileSync(new URL('../ios/Near/' + name + '.swift', import.meta.url), 'utf8')
const chat = swift('ChatView')
const driver = swift('ScrollOffsetKey')
const frame = chat.slice(chat.indexOf('UIResponder.keyboardWillChangeFrameNotification'), chat.indexOf('private func pushToast'))
assert.match(frame, /kbHeight/)
assert.doesNotMatch(frame, /scrollTo|Task\.sleep|withAnimation|contentOffset/)
assert.doesNotMatch(chat, /\.task\(id: kbHeight|keyboard(Will|Did)HideNotification|\.onChange\(of: kbHeight/)
assert.doesNotMatch(chat.match(/private var compactStage.*$/m)[0], /kbHeight|inputFocused/)
const list = chat.slice(chat.indexOf('private var messageLayer:'), chat.indexOf('private var jumpBottomButton:'))
assert.doesNotMatch(list, /asyncAfter|Task\.sleep|\.task\(/)
assert.ok(list.includes('ChatResizeAnchor(following: following)'))
assert.ok(list.includes('guard height > 0, height < old, followBottom else { return }'))
assert.ok(driver.includes('case .interacting, .decelerating: onChange(.user)'))
assert.ok(!driver.includes('case .tracking, .interacting'))
const anchors = driver.match(/\.defaultScrollAnchor\(following \? \.(\w+) : \.(\w+), for: \.sizeChanges\)/)
const legacy = driver.match(/\.defaultScrollAnchor\(following \? \.(\w+) : \.(\w+)\)/)
assert.deepEqual(anchors.slice(1), legacy.slice(1))
const distance = chat.slice(chat.indexOf('private func handleBottomDistance'), chat.indexOf('private func updateJumpButton'))
assert.match(distance, /else if scrollYRef\.userDriving \{[\s\S]*following = atBottom/)
assert.match(chat, /var followBottom: Bool \{ following && !scrollYRef\.userDriving && !scrollYRef\.jumpingToBottom \}/)

function simulate(os, history, content) {
  let height = 620
  let bottom = Math.max(0, content - height)
  let y = history ? 380 : bottom
  let commands = 0
  function layout(next, growth = 0) {
    const old = height
    const before = commands
    height = next
    content += growth
    bottom = Math.max(0, content - height)
    y = Math.min(y, bottom)
    if (os >= 17) {
      const anchor = (os === 17 ? legacy : anchors)[history ? 2 : 1]
      if (anchor === 'bottom') y = bottom
    } else if (!history && (growth || height < old)) {
      y = bottom
      commands++
    }
    if (height >= old && !growth) assert.equal(before, commands)
    assert.equal(y, history ? 380 : bottom)
  }
  for (const next of [310, 310, 338, 310, 620, 620, 310, 440, 355, 620, 320, 620]) layout(next)
  layout(320)
  layout(320, 120)
  layout(620)
  if (history || os >= 17) assert.equal(commands, 0)
}
for (const os of [16, 17, 18]) {
  simulate(os, false, 2400)
  simulate(os, true, 2400)
  simulate(os, false, 190)
  console.log('PASS', os === 18 ? '18+' : os, '键盘几何模型，含反向切换、历史、贴底、流式与短内容')
}
