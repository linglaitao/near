// 模型清单相关的**判定逻辑单独一份**，`ui-check.mjs` 和
// `verify-model-switch.mjs` 都从这里取。
//
// **为什么要抽出来**：上一版反向验证自己抄了一份正则，于是出现
// 「ui-check 已经收紧、反向验证还在用旧宽松版」的情况：
// 我把抄错的 `_request` 加回去，反向验证说「红」，而真断言说「绿」——
// 两个结论打架，谁也不知道哪边错了。
//
// **反向验证必须验真断言。** 复制一份等于验一份自己的影子。

/// 从源码里切出某个调用点的**实际代码窗口**（剥掉注释行）。
///
/// 注释里会写「不许带 `_request`」这种解释，不剥的话断言永远红
export function callWindow(src, anchor, span = 900) {
  const i = src.indexOf(anchor);
  if (i < 0) return "";
  const raw = src.slice(i, i + span)
    .split("\n")
    .filter((l) => !l.trim().startsWith("//"))
    .join("\n");
  return raw;
}

/// `session/modelCatalog` 的 args 必须是空对象，而且**不许带 `_request`**。
///
/// 这个接口 descriptor 是 `parameters: []`
/// （`dsh-api-session-controller/lib/typert.host.js:2200-2212`），
/// 多一个字段就回 `gateway/arguments-invalid: unexpected "_request"`。
///
/// **判据按「args 那一行」看，不用正则去配嵌套括号。**
/// 上一版我拿 `\[[^\]]*\]` 去配，遇到 `["_request": [String: Any]()]`
/// 这种嵌套方括号就在第一个 `]` 处截断，两边都判不对
export function modelCatalogArgsOk(src) {
  const win = callWindow(src, 'endpoint: "session/modelCatalog"');
  if (!win) return false;
  const line = win.split("\n").find((l) => /args:/.test(l));
  if (!line) return false;
  const body = line.slice(line.indexOf("args:") + 5).trim();
  // 空对象/空字典都算对；同时不许出现 `_request`
  return /^\[\s*:\s*\]\s*,?$/.test(body) && !/_request/.test(body);
}

/// 失败必须写进 `modelCatalogError`（赋值，不是只出现在注释里）
export function writesCatalogError(src) {
  return /^\s*modelCatalogError = /m.test(
    src.split("\n").filter((l) => !l.trim().startsWith("//")).join("\n")
  );
}

/// 界面必须**真的读**它（`store.` / `settings.` 前缀那种读，不是声明）
export function readsCatalogError(...srcs) {
  return srcs.some((s) => /(store|settings)\.modelCatalogError/.test(s));
}

/// 设置页的选中态判据：provider + modelId 两样都得上。
///
/// 复合键 `id`（`provider/model`）跟裸 `currentModelId` 比永远不相等
export function identityOk(src) {
  const code = src.split("\n").filter((l) => !l.trim().startsWith("//")).join("\n");
  return /model\.modelId == settings\.currentModelId[\s\S]{0,160}?model\.provider == \(settings\.currentProvider/.test(code)
    && !/model\.id == settings\.currentModelId/.test(code);
}

/// 清单空了要有自救入口
export function hasReload(src, chat) {
  return /func reloadModelCatalog/.test(src) && /store\.reloadModelCatalog/.test(chat);
}
