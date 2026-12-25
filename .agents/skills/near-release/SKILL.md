---
name: near-release
description: near 版本发布流程。打包、更新清单、推送 TG 收藏时使用：推送触发 GitHub Actions 构建，下载校验 ipa，记更新清单，推送产物。
---

# near-release · 版本发布

前提：已跑 `node tools/preflight.mjs` 输出「全部通过，可以推」。

## 1. 提交与推送

- 在 near-repo 用 `git -c core.autocrlf=false`（git 在 C:\tools\PortableGit\cmd\git.exe）。
- 推送 main 会触发 `.github/workflows/ios.yml`（macos-15-intel，约 10–20 分钟），产出 Release `build-N` 的 `Near-unsigned.ipa`。
- 只有文档提交也会触发构建，属正常。

## 2. 等待与下载

- 用 GitHub API 查 runs（本机走代理 http://127.0.0.1:7897）。
- 下载用多线程分片（runs/_dl_multi.py 16 线程），单线程很慢。

## 3. 校验

- 记录：文件字节数、SHA256、`NearBuildCommit`（用 runs/_ipa_inspect.py 检查 Info.plist）。
- 构建失败时：抓 job 日志看 `error:`，修完再推，不要硬猜。

## 4. 更新清单

- 在 `near-repo/更新清单.md` 最上面加一条：commit 短 hash、build 号、大小、SHA256、改动要点。
- 提交并推送（只改清单）。

## 5. 推送产物

- 用 `near-repo/tools/push_ipa_tg.py <ipa> "<说明>"` 推到 TG 收藏夹（返回 saved msg id）。
- 报告时给出：build 号、commit、大小、SHA256、msg id。

## 不要做

- 不擅自打包：等用户明确说打包/打。
- 不改检查脚本、不删已有清单条目。
