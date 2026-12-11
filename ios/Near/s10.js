const fs=require('fs');
const files=fs.readdirSync('.').filter(f=>f.endsWith('.swift'));
for(const kw of ['accessibilityHint','"think"','PresetChoice','lastAttemptFailure','transcriptLevel','collapseTiming','foldedReplies','autoCollapseIfNeeded','collapseOnNewInputIfNeeded','showsThinking','showsArguments','showsResult','showsToolLines']){
 console.log('\n### '+kw);
 for(const f of files){ fs.readFileSync(f,'utf8').split('\n').forEach((l,i)=>{ if(l.includes(kw)) console.log(`  ${f}:${i+1}: ${l.trim().slice(0,100)}`); }); }
}
