const fs=require('fs');
const t=fs.readFileSync('Theme.swift','utf8');
const m=t.match(/enum Icon[\s\S]*?\n}/);
console.log(m?m[0]:'no Icon');
const a=fs.readFileSync('Models.swift','utf8');
const mm=a.match(/struct Attachment[\s\S]*?\n}/);
console.log(mm?mm[0]:'no Attachment');
