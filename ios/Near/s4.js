const fs=require('fs');
const lines=fs.readFileSync('ChatView.swift','utf8').split('\n');
// 找 @ViewBuilder 后紧跟的函数，检查函数体里是否有顶层 return
for(let i=0;i<lines.length;i++){
  if(/@ViewBuilder/.test(lines[i])){
    // 找下一个 func
    let j=i+1; while(j<lines.length && !/func /.test(lines[j])) j++;
    if(j>=lines.length) continue;
    // 函数体范围
    let depth=0,started=false,end=j;
    for(let k=j;k<lines.length;k++){
      for(const ch of lines[k]){ if(ch==='{'){depth++;started=true;} else if(ch==='}'){depth--;} }
      if(started&&depth===0){end=k;break;}
    }
    const body=lines.slice(j,end+1);
    const rets=body.filter(l=>/^\s{8}return /.test(l));
    const lets=body.filter(l=>/^\s{8}let /.test(l)).length;
    console.log(`@ViewBuilder L${j+1}: ${lines[j].trim().slice(0,70)} | bodyLet=${lets} return=${rets.length}`);
  }
}
console.log('--- some View 函数里的顶层 return / let');
