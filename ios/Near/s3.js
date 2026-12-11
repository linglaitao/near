const fs=require('fs');
const t=fs.readFileSync('EngineChatService.swift','utf8');
const i=t.indexOf('struct UserQuestion');
console.log(t.slice(i-400,i+2600));
