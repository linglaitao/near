const fs=require('fs');
function analyze(f){
  const lines=fs.readFileSync(f,'utf8').split('\n');
  // 屏蔽注释与字符串做深度计算
  let depth=0; const dep=[];
  const clean=[];
  let inBlock=false,inStr=false;
  for(const raw of lines){
    let d=depth, buf='';
    let i=0, s=raw, st=inStr?'s':'c';
    let k=0;
    while(k<s.length){
      const c=s[k];
      if(st==='c'){
        if(s.startsWith('//',k)) break;
        if(s.startsWith('/*',k)){inBlock=true;k+=2;continue;}
        if(inBlock){ if(s.startsWith('*/',k)){inBlock=false;k+=2;continue;} k++; continue;}
        if(c==='"'){st='s';k++;continue;}
        if(c==='{'){depth++;k++;continue;}
        if(c==='}'){depth--;k++;continue;}
        k++;continue;
      } else {
        if(c==='\\'){k+=2;continue;}
        if(c==='"'){st='c';}
        k++;continue;
      }
    }
    inStr = st==='s';
    clean.push({d, line: s.trim()});
    dep.push(d);
  }
  return clean;
}
function report(f){
  const rows=analyze(f);
  const res=[];
  for(let i=0;i<rows.length;i++){
    const r=rows[i];
    if(!/\{\s*$/.test(r.line)) continue;
    // 语句块：头含 VStack/HStack/ZStack/Group/\.overlay/.background/.toolbar/.contextMenu 等
    const head=r.line;
    if(!/(VStack|HStack|ZStack|Group|LazyVStack|ScrollView|overlay|background|toolbar|contextMenu|label|body|View)/.test(head)) continue;
    // 统计子块内 depth = r.d+1 的顶层语句数
    let cnt=0, seen=[];
    for(let j=i+1;j<rows.length;j++){
      if(rows[j].d<=r.d) break;
      if(rows[j].d===r.d+1){
        const t=rows[j].line;
        if(t==='' || t.startsWith('//')) continue;
        cnt++; if(seen.length<20) seen.push(t.slice(0,40));
      }
    }
    if(cnt>=10) res.push({line:i+1, cnt, head:head.slice(0,60)});
  }
  console.log('=== '+f);
  res.forEach(x=>console.log(`L${x.line} 子视图≈${x.cnt}  ${x.head}`));
  if(!res.length) console.log('(没有明显超过 10 子视图的容器)');
}
['ChatView.swift','SettingsView.swift','AppStore.swift','EngineChatService.swift','SettingsData.swift'].forEach(report);
