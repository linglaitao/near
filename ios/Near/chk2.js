const fs=require('fs');
const chat=fs.readFileSync('ChatView.swift','utf8');
const store=fs.readFileSync('AppStore.swift','utf8');
// 收集 AppStore 里定义的成员
const members=new Set();
for(const m of store.matchAll(/(?:^|\n)\s*(?:@Published\s+(?:private\(set\)\s+)?|@MainActor\s+)?(?:private(?:\(set\))?\s+|public\s+|internal\s+)?(?:static\s+)?(?:var|let|func)\s+([A-Za-z_]\w*)/g)) members.add(m[1]);
const used=new Set();
for(const m of chat.matchAll(/store\.([A-Za-z_]\w*)/g)) used.add(m[1]);
const missing=[...used].filter(x=>!members.has(x)).sort();
console.log('store 上用到但 AppStore 里没找到的:', missing.join(', ')||'(无)');
console.log('---- members 数量', members.size);
// ChatView 内 Self.xxx
const selfUsed=new Set();
for(const m of chat.matchAll(/Self\.([A-Za-z_]\w*)/g)) selfUsed.add(m[1]);
const defs=new Set();
for(const m of chat.matchAll(/(?:^|\n)\s*(?:private\s+|static\s+|@ViewBuilder\s+|private\s+static\s+)*func\s+([A-Za-z_]\w*)|(?:^|\n)\s*(?:private\s+)?static\s+(?:let|var)\s+([A-Za-z_]\w*)|(?:^|\n)\s*(?:private\s+)?(?:let|var)\s+([A-Za-z_]\w*)/g)) {defs.add(m[1]||m[2]||m[3]);}
console.log('Self. 用到但 ChatView/全局里没定义(可能来自全局类型):', [...selfUsed].filter(x=>!defs.has(x)).join(', '));
