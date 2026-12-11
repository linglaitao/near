const fs=require('fs');
const files=fs.readdirSync('.').filter(f=>f.endsWith('.swift'));
const isol={'EngineSettings':'@MainActor','EnginePermission':'@MainActor','EnginePresets':'@MainActor','EngineState':'@MainActor','CaptionQueue':'@MainActor','NearMCPRegister':'@MainActor','EngineHistory':'@MainActor'};
for(const f of files){
  const lines=fs.readFileSync(f,'utf8').split('\n');
  lines.forEach((l,i)=>{
    for(const k of Object.keys(isol)){
      if(l.includes(k+'.shared')) console.log(`${f}:${i+1}: ${l.trim().slice(0,100)}`);
    }
  });
}
