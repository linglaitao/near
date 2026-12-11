const fs=require('fs');
const t=fs.readFileSync('Models.swift','utf8');
const i=t.indexOf('struct ChatMessage');
console.log(t.slice(i,i+1800));
