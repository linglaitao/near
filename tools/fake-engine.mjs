// 假引擎：验证「网页 ⇄ 真网络流」这条链路能不能跑通。
// 它不说 @@EV 以外的话，也故意把行切碎——跟真引擎吐 chunk 一个德性。
//
//   node tools/fake-engine.mjs 8898
//
// 然后在调试台里点「⇄ 连引擎」，或者直接开：
//   http://127.0.0.1:8899/viz-lab.html?lab=1&sse=http://127.0.0.1:8898/stream

import { createServer } from 'node:http';

const PORT = Number(process.argv[2] || 8898);

// 一轮完整的动作，中间掺两句普通正文（验证正文和 @@EV 能分得开）
const SCRIPT = [
  '好，先看 22。',
  '@@EV {"t":"job_start","job":"e1","target":"1.2.3.4","port":22,"label":"SSH","from":"192.168.1.5"}',
  '@@EV {"t":"think","job":"e1","text":"先确认 22 开没开"}',
  '@@EV {"t":"reason","job":"e1","text":"目标 1.2.3.4，先只探 22。这个 IP 在法兰克福，延迟大概 200ms，命令别设太短的超时。"}',
  '@@EV {"t":"tool_start","job":"e1","text":"nmap -sV -p22 1.2.3.4"}',
  '@@EV {"t":"line","job":"e1","stage":"recon","tool":"nmap -sV -p22 1.2.3.4","detail":"端口扫描"}',
  '@@EV {"t":"stage","job":"e1","stage":"recon","ok":true,"summary":"22/tcp open ssh OpenSSH 7.4"}',
  '@@EV {"t":"tool_end","job":"e1","ok":true,"text":"22/tcp open ssh OpenSSH 7.4"}',
  '7.4，老版本了。',
  '@@EV {"t":"think","job":"e1","text":"7.4，试几个弱口令"}',
  '@@EV {"t":"tool_start","job":"e1","text":"hydra -l root -P pass.txt ssh://1.2.3.4"}',
  '@@EV {"t":"line","job":"e1","stage":"trial","tool":"hydra -l root -P pass.txt ssh://1.2.3.4","detail":"弱口令"}',
  '@@EV {"t":"hit","job":"e1","text":"root:Passw0rd"}',
  '@@EV {"t":"stage","job":"e1","stage":"trial","ok":true,"summary":"1 valid password found root:Passw0rd"}',
  '@@EV {"t":"line","job":"e1","stage":"takeover","tool":"ssh root@1.2.3.4","detail":"拿权限"}',
  '@@EV {"t":"stage","job":"e1","stage":"takeover","ok":true,"summary":"uid=0(root) gid=0(root)"}',
  '@@EV {"t":"result","job":"e1","text":"root@1.2.3.4"}',
  '@@EV {"t":"job_end","job":"e1","result":"success","summary":"拿到 root"}',
  '一轮打完。'
].join('\n') + '\n';

createServer((req, res) => {
  const url = (req.url || '/').split('?')[0];

  if (url === '/stream') {
    res.writeHead(200, {
      'Content-Type': 'text/event-stream; charset=utf-8',
      'Cache-Control': 'no-cache',
      'Connection': 'keep-alive',
      'Access-Control-Allow-Origin': '*'
    });
    res.write(': connected\n\n');

    let i = 0;
    let timer = null;

    const push = () => {
      if (i >= SCRIPT.length) {
        res.write('event: done\ndata: {"c":"\\n"}\n\n');
        clearInterval(timer);
        return;
      }
      // 每次切 4~37 个字符，几乎必然从某一行中间切断——这就是要验的东西
      const n = 4 + Math.floor(Math.random() * 34);
      const chunk = SCRIPT.slice(i, i + n);
      i += n;
      // 用 JSON 包一层，SSE 才不会把换行当分隔符吃掉
      res.write('data: ' + JSON.stringify({ c: chunk }) + '\n\n');
    };

    timer = setInterval(push, 55);
    req.on('close', () => clearInterval(timer));
    return;
  }

  if (url === '/') {
    res.writeHead(200, { 'Content-Type': 'text/plain; charset=utf-8' });
    res.end('fake engine · GET /stream 拿 SSE\n');
    return;
  }

  res.writeHead(404); res.end('404');
}).listen(PORT, '127.0.0.1', () => {
  console.log('假引擎 http://127.0.0.1:' + PORT + '/stream');
  console.log('调试台：http://127.0.0.1:8899/viz-lab.html?lab=1&sse=http://127.0.0.1:' + PORT + '/stream');
});
