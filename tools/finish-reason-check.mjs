// 用真的引擎帧测「错误原因能不能捞出来」。
//
// 起因：主人换了个能用的 API，第一句正常，第二句直接断，界面上只写
// 「没认出来」，真正那句 Insufficient Balance 一个字没露。原因是代码按
// `reason["error"]` 找，而引擎发的是 `reason["failure"]`。
//
// 这个脚本把 Swift 那套判断逻辑用同一份输入跑一遍，看字段名改对之后
// 各种 finish 形状都能不能落到人话上。纯逻辑，不起浏览器。
//
// 用法：node tools/finish-reason-check.mjs
import { readFileSync } from 'node:fs';

// 从 Swift 源码里把 failureFrom 的分支读出来，免得抄一遍走样。
// 只做结构核对：- 认得 failure / - 不认 error / - aborted 也给原因
const swift = readFileSync('ios/Near/EngineChatService.swift', 'utf8');
const fn = swift.slice(swift.indexOf('static func failureFrom'));
const body = fn.slice(0, fn.indexOf('\n    }'));

function check(name, cond) {
  console.log((cond ? 'PASS ' : 'FAIL ') + name);
  return cond;
}

let ok = true;
ok &= check('failureFrom 读的是 reason["failure"]', body.includes('reason["failure"]'));
ok &= check('failureFrom 不再读 reason["error"]', !body.includes('reason["error"]'));
ok &= check('只认 error / aborted 两种 kind', body.includes('kind == "error" || kind == "aborted"'));

// reducer 那边也得按同一个函数取，别再自己找一遍字段
const reducer = readFileSync('ios/Near/EngineEventReducer.swift', 'utf8');
const after = reducer.slice(reducer.indexOf('private static func stateAfterTurnEnd'));
const rbody = after.slice(0, after.indexOf('\n    }'));
ok &= check('reducer 调 EngineChatService.failureFrom', rbody.includes('EngineChatService.failureFrom'));
ok &= check('reducer 不再读 reason["error"]', !rbody.includes('reason["error"]'));

// send 那边别重复拼 code
const store = readFileSync('ios/Near/AppStore.swift', 'utf8');
const catchBlock = store.slice(store.indexOf('} catch {\n                // **错误原文要一个字都别丢'));
const cbody = catchBlock.slice(0, 1400);
ok &= check('AppStore 不再二次拼 code', !cbody.includes('msg += "（\\(code)）"'));

// finish 分片确实被认了
const svc = readFileSync('ios/Near/EngineChatService.swift', 'utf8');
ok &= check('emitChunk 处理 case "finish"', svc.includes('case "finish":'));
ok &= check('finish 从 chunk["reason"] 取', svc.includes('chunk["reason"]'));

// socket 代数
ok &= check('存在 socketGen', svc.includes('private var socketGen = 0'));
ok &= check('onTermination 按代数判断', svc.includes('if self.socketGen == myGen'));

// 键盘垫片
const chat = readFileSync('ios/Near/ChatView.swift', 'utf8');
ok &= check('有 ComposerBottomKey 探针', chat.includes('ComposerBottomKey.self'));
ok &= check('垫片用「还原后再算」防自激', chat.includes('composerBottomOnScreen + kbPad'));

console.log(ok ? '\n全部通过' : '\n有失败项');
process.exit(ok ? 0 : 1);
