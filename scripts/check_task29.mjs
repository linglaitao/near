// 本机可跑的接线检查。真实手势、计时、存活与声音另做真机验收。
import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';

const read = path => readFileSync(new URL('../' + path, import.meta.url), 'utf8');
const swift = name => read('ios/Near/' + name + '.swift');
const has = (src, pieces) => {
  for (const part of pieces) assert.ok(src.includes(part), 'Missing ' + part);
};
const project = read('ios/project.yml');
has(project, ['NEAR_DIRECT', 'Native/NearDevice.h', 'libnear_device.a', 'cargo build', 'aarch64-apple-ios']);
for (const path of ['ios/project.yml', 'ios/project-direct.yml', '.github/workflows/ios.yml']) {
  assert.doesNotMatch(read(path), /NEAR_LEGACY_PAIRING/);
}
for (const file of readdirSync(new URL('../ios/Near/', import.meta.url)).filter(s => s.endsWith('.swift'))) {
  let active = true;
  for (const line of read('ios/Near/' + file).split(/\r?\n/)) {
    if (line.trim() === '#if NEAR_LEGACY_PAIRING') active = false;
    if (line.trim() === '#endif') active = true;
    if (active && !line.trim().startsWith('//')) {
      assert.doesNotMatch(line, /ICTRLClient|NearICTRL|:8200|iCTRLUITests/, file);
    }
  }
}
console.log('PASS  默认真机工程、旧客户端隔离及设置路由');
const control = swift('NearPhoneControl');
has(control, ['if let capture', 'frame?.id == current.id', 'try input.validate', 'if sampling',
  'unconfirmed = true', 'try await source.send', 'token == generation', 'current.valid(at: clock.now)']);
assert.equal(control.match(/source\.send\(/g)?.length, 1);
const direct = swift('NearDirectControl');
has(direct, ['app.isProtectedDataAvailable', 'app.applicationState == .active', 'ObjectIdentifier(view) == screen.focused',
  '!field.isSecureTextEntry', '.oneTimeCode', '.insertText(text)', 'link.request(.swipe', 'link.request(.hold']);
has(swift('NearAbility'), ['phoneInfo, phoneScreenshot, phoneTap, phoneHold, phoneSwipe, phoneType']);
has(swift('NearDeviceLink'), ['tap, swipe, hold, warm', 'Data(bytesNoCopy:', 'near_reply_free']);
has(read('ios/Native/lib.rs'), ['(10, State::Ready', '(7..=9, State::Ready', 'link.start_display', 'link.warm()']);
has(read('ios/Native/Input.rs'), ['if device.cancelled()', 'hid.send_report(surface, up)', 'self.hid.as_mut()']);
has(read('ios/Native/Capture.rs'), ['self.capture_service.is_none()', 'socket.recv()', 'self.drain.abort()']);
has(swift('NearPhoneTimings'), ['uptimeNanoseconds', 'P50', 'P95', 'samples.count > 60']);
console.log('PASS  帧、输入、通道复用和耗时报告');
for (const name of ['ChatView', 'SettingsView']) has(swift(name), ['StopReadingButton()']);
has(swift('VoicePage'), ['if speaker.isSpeaking', 'speaker.stop()', '停止朗读']);
const speaker = swift('NearSystemAbility').split('final class NearSpeaker:')[1];
const stop = speaker.split('func stop() {')[1].split('private func reserveOutput')[0];
has(stop, ['sayGen += 1', 'remainingSpeech = nil', 'synth.stopSpeaking(at: .immediate)',
  'lingqueTask?.cancel()', 'apiTask?.cancel()', 'apiPlayer?.stop()', 'lingqueWS?.cancel', 'endPlayback()']);
has(speaker, ['playbackPhase = "speaking"', 'playbackPhase = "synthesizing"', 'playbackPhase = nil']);
console.log('PASS  两处停止按钮、合成和播放取消');
has(swift('RootView'), ['store.refreshLiveActivity()', 'openActivity(url)', 'store.openEngineSession(row)',
  'store.hasExternalEntryDraft', 'NearTunnelCheck.shared.leaveForeground()', '$playbackPhase']);
has(swift('NearLiveActivity'), ['Activity.request(', 'targetSession: value.sid', 'await previous?.value',
  'applicationState != .background', 'dismissalPolicy: .after', 'endedAt: Date()']);
has(read('ios/NearWidget/NearLiveActivityWidget.swift'), ['compactLeading:', 'compactTrailing:', 'DynamicIslandExpandedRegion',
  'Text(start, style: .timer)', 'URLQueryItem(name: "session"', '进行中', '完成', 'detail(context.state)']);
console.log('PASS  任务和朗读同步、紧凑岛与展开岛、会话深链和结束收起');
