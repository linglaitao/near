const fs=require('fs');
const chat=fs.readFileSync('ChatView.swift','utf8');
for(const s of ['kbTop','composerGap','lastScrollY','expandModels','expandModes','thinkingBody','sheetOpen','chromeHidden','showCharacter','store.busy','agentPresetName','modeSubtitle']){
  const n=(chat.match(new RegExp(s.replace(/[.*+?^${}()|[\]\\]/g,'\\$&'),'g'))||[]).length;
  console.log(s.padEnd(18), n);
}
console.log('--- combo sheet 修饰符顺序');
chat.split('\n').forEach((l,i)=>{ if(/\.sheet\(|\.fullScreenCover\(|\.alert\(/.test(l)) console.log((i+1)+': '+l.trim()); });
