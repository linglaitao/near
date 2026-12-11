const fs=require('fs');
for(const f of ['ChatView.swift','SettingsView.swift','AppStore.swift']){
 const lines=fs.readFileSync(f,'utf8').split('\n');
 lines.forEach((l,i)=>{ if(/@ViewBuilder/.test(l)){
   // 找后面第一条非注释、非空行
   let j=i+1; while(j<lines.length && (/^\s*\/\//.test(lines[j])||lines[j].trim()==='')) j++;
   console.log(`${f}:${i+1}  ->  ${(lines[j]||'').trim().slice(0,90)}`);
 }});
}
