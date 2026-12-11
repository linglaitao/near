const fs=require('fs');
const files=fs.readdirSync('.').filter(f=>f.endsWith('.swift'));
const src=files.map(f=>[f,fs.readFileSync(f,'utf8')]);
const syms=['func oneLine','lastAttemptFailure','struct UserQuestion','struct Answer','var userQuestion','func answerUserQuestion','func dismissUserQuestion','var userQuestionNotice','func roundKey','var workspaces','func requestWorkspace','var historyHasMore','var viewingEngineHistory','func retryHistory','enum Icon','struct NamePill','func glassMorph','enum CharacterID','struct Attachment','func chooseAgentPreset','var agentPresets','var agentPresetError','var isUsable','var broken','struct EngineImage','func from(data','enum MarkdownTableModel','struct MarkdownTable'];
for(const s of syms){
 const hits=src.filter(([f,t])=>t.includes(s)).map(([f])=>f);
 console.log(s.padEnd(34), hits.join(',')||'*** MISSING ***');
}
