// 单独运行的源码回归。检查每条路径实际调用的清理、重试和发送逻辑，不模拟 iOS 音频服务。
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'

const swift = name => readFileSync(new URL('../ios/Near/' + name + '.swift', import.meta.url), 'utf8')
const ear = swift('NearEar')
const chat = swift('ChatView')
const lingque = swift('LingqueInput')
function method(name, source = ear) {
  const start = source.indexOf('func ' + name + '(')
  assert.ok(start >= 0, name)
  return source.slice(start, source.indexOf('\n    }', start))
}
function ordered(body, ...parts) {
  let from = 0
  for (const part of parts) {
    const at = body.indexOf(part, from)
    assert.ok(at >= 0, body.split('\n')[0] + ' missing ' + part)
    from = at + part.length
  }
}

const start = method('start')
ordered(start, 'stop()', 'isListening = true', 'self.generation == token', 'guard ok else { self.fail(',
  'requestAuthorization', 'self.generation == token', 'case .restricted: self.fail(', 'default: self.fail(')
const begin = method('begin')
ordered(begin, 'kind == "lingque" ? NearVoiceConfig.apiKey : ""', 'supportsOnDeviceRecognition',
  'guard nativeAvailable || !key.isEmpty', 'local && key.isEmpty', 'makeRequest(onDevice: false)',
  'setRecording(true)', 'active = true', 'try session.setCategory', 'guard format.sampleRate > 0',
  'node.installTap', 'try engine.start()', 'checkMicrophone()', 'recognize(service', 'catch', 'fail(')
assert.match(method('makeRequest'), /requiresOnDeviceRecognition = onDevice/)
assert.match(method('checkMicrophone'), /recordingID == id.*\n.*engine.isRunning.*hasRecentInput.*\n.*self.fail/)
ordered(method('append'), 'pending < 64', 'delivery.async', 'target.input.append(copy)', 'target.retry?.append(copy)')
assert.match(method('endAudio'), /delivery.async/)

const recognize = method('recognize')
ordered(recognize, 'generation == token', 'buffers?.input === input', 'self.update(text)', 'if let error',
  'handleFailure', 'else if result?.isFinal', 'noSpeech', 'complete()', 'if finishing { feed.endAudio(input) }')
const failure = method('handleFailure')
for (const code of [1107, 1300, 1700, 1110]) assert.ok(failure.includes('("kAFAssistantErrorDomain", ' + code + ')'))
for (const code of [102, 201]) assert.ok(failure.includes('("kLSRErrorDomain", ' + code + ')'))
assert.doesNotMatch(ear, /请在语音模型选择伶鹊/)
const fallback = method('fallback')
ordered(fallback, 'if !key.isEmpty { useCloud', 'guard let retry = buffers?.retry', 'fail(reason)',
  'systemMode = true', 'buffers = SpeechBuffers(input: retry)', 'if !finishing', 'feed.attach',
  'recognition?.cancel()', 'recognize(service, input: retry, key: "")')
assert.doesNotMatch(fallback, /begin\(\)|installTap|engine.start|makeRequest|complete\(\)/)
ordered(method('watchRecognition'), 'generation == token', 'self.fail(', 'self.fallback(', 'asyncAfter')
ordered(method('endUtterance'), 'guard !finishing, tapped else { stop()', 'finishing = true',
  'stopCapture()', 'backup.finish()', 'prepareNextSentence() } else { stopCapture()', 'feed.endAudio', 'watchRecognition')
ordered(method('complete'), '!continuous && !finishing', 'prefix = partial', 'restart()', 'return',
  'let done = callback', 'if continuous', 'restart()', 'stop()', 'if !text.isEmpty { done?(text) }')
ordered(method('fail'), 'stop()', 'notice = message')
assert.doesNotMatch(method('fail'), /complete\(|callback\?|onPartial\?/)
ordered(method('stop'), 'recordingID = UUID()', 'isListening = false', 'continuous = false', 'releaseInput()',
  'systemMode = false', 'partial = ""', 'callback = nil', 'onPartial = nil', 'stopped?()')
ordered(method('releaseInput'), 'generation += 1', 'deadline?.cancel()', 'stopCapture()', 'nextBuffers = nil',
  'nextBackup?.close()', 'backup?.close()', 'cancelRecognition()', 'finishing = false')
ordered(method('stopCapture'), 'micCheck?.cancel()', 'feed.detach()', 'silence?.cancel()', 'engine.stop()',
  'removeTap', 'tapped = false', 'active = false', 'setRecording(false)')
ordered(method('cancelRecognition'), 'buffers = nil', 'feed.endAudio', 'recognition?.cancel()',
  'recognition = nil', 'recognizer = nil')
ordered(method('close', lingque), 'failed = nil', 'socket?.cancel', 'socket = nil', 'pending.removeAll()')
assert.match(method('finish', lingque), /asyncAfter[\s\S]*failed\?/)
ordered(chat, 'ear.listen(onPartial:', 'store.input = t', 'onDone:', 'recording == ear.recordingID',
  'generation == store.sessionGeneration', 'store.input == text', 'sendWithAttachments()')
assert.match(method('sendWithAttachments', chat), /ear.isListening && !ear.continuous.*ear.stop\(\)/)
console.log('PASS 语音输入源码回归 · 授权、启动、重试、超时、取消、连续换句、释放、发送保护')
