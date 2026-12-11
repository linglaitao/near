const fs=require('fs');
function strip(s){
 let out=[],i=0,n=s.length,st='c';
 while(i<n){const c=s[i];
  if(st==='c'){
   if(s.startsWith('//',i)){let j=s.indexOf('\n',i);i=j<0?n:j;continue;}
   if(s.startsWith('/*',i)){let j=s.indexOf('*/',i+2);i=j<0?n:j+2;continue;}
   if(s.startsWith('"""',i)){let j=s.indexOf('"""',i+3);i=j<0?n:j+3;out.push(' "" ');continue;}
   if(c==='"'){st='s';out.push(' ');i++;continue;}
   out.push(c);i++;
  }else{
   if(c==='\\'){i+=2;continue;}
   if(c==='"'){st='c';}
   i++;
  }
 }
 return out.join('');
}
for(const f of ['ChatView.swift','AppStore.swift','SettingsData.swift','SettingsView.swift','EngineChatService.swift']){
 const t=strip(fs.readFileSync(f,'utf8'));
 const pair={'}':'{',')':'(',']':'['};
 let stack=[],line=1,bad=null;
 for(const ch of t){
  if(ch==='\n')line++;
  else if('{(['.includes(ch))stack.push([ch,line]);
  else if('})]'.includes(ch)){
   if(!stack.length||stack[stack.length-1][0]!==pair[ch]){bad=[ch,line,stack[stack.length-1]];break;}
   stack.pop();
  }
 }
 console.log(f, bad||stack.length? 'BAD':'OK', JSON.stringify(bad), JSON.stringify(stack.slice(-6)));
}
