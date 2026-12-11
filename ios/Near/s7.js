const fs=require('fs');
const t=fs.readFileSync('EngineChatService.swift','utf8').split('\n');
const mainActor=['EngineState.shared','EngineSettings.shared','EnginePresets.shared','EnginePermission.shared','AppStore.shared'];
t.forEach((l,i)=>{ if(mainActor.some(s=>l.includes(s))) console.log(`E${i+1}: ${l.trim().slice(0,110)}`); });
