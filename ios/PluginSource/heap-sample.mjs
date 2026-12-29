// 由 compose.py 接在主引擎 preload 末尾。只记录数值，不读取命令行、环境或会话内容。
// 宿主触及 V8 上限时直接 Stop，不能指望 exit 回调还能运行。
try {
  if ((await import('node:worker_threads')).isMainThread) {
    const { getHeapStatistics } = await import('node:v8');
    const started = Date.now();
    const mib = n => Math.round(n / 1048576);
    const sample = () => {
      try {
        if (!process.stderr.writable || process.stderr.writableNeedDrain) return;
        const heap = getHeapStatistics();
        const stats = [Math.floor((Date.now() - started) / 1000), mib(heap.used_heap_size),
          mib(heap.heap_size_limit), mib(heap.external_memory)];
        process.stderr.write('[near-heap] ' + stats.join(' ') + '\n');
      } catch { /* 退出期间流可能已关闭。 */ }
    };
    sample();
    setInterval(sample, 5000).unref();
  }
} catch { /* 嵌入版缺少诊断模块时不能阻止引擎启动。 */ }
