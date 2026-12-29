# 离线中文听写与连续输入

## 选型与体积

| 方案 | 包内成本、授权与取舍 |
| --- | --- |
| [whisper.cpp v1.8.3](https://github.com/ggml-org/whisper.cpp/tree/v1.8.3) + [多语种 tiny Q5_1](https://huggingface.co/ggerganov/whisper.cpp/blob/main/ggml-tiny-q5_1.bin) | 选用。权重 32,152,673 字节，CPU + Accelerate，录完识别。推理库和 [Whisper 权重](https://github.com/openai/whisper/blob/v20250625/LICENSE) 均为 MIT，两个许可随包分发。中文短句优先，专名、口音和噪声需实测。 |
| [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) + [中文流式 Zipformer CTC int8](https://github.com/k2-fsa/sherpa-onnx/releases/tag/asr-models) | 2025-04-01 small 模型压缩档约 21.3 MB，另需 ONNX Runtime。框架为 Apache-2.0，需另核权重和词表再分发许可。可作后续流式方案。 |
| [Apple SpeechAnalyzer](https://developer.apple.com/documentation/speech/bringing-advanced-speech-to-text-capabilities-to-your-app) | iOS 26 起，系统框架，应用无须带权重。中文资源可用性和首次下载由系统管理，无法覆盖 iOS 16 和首次打开即断网的情况。 |

模型不入 Git。构建工作流在生成工程前执行 `scripts/prepare_offline_asr.sh`，下载指定版本源码、模型、许可并校验 SHA-256，交叉编译 iOS 16 arm64 静态库。下载或校验失败则构建失败。成品再校验包内权重和许可。内置 Tiny 保证首次离线可用。首次本地听写在非昂贵、非受限的 Wi-Fi 下尝试下载 [多语种 Base Q5_1](https://huggingface.co/ggerganov/whisper.cpp/blob/main/ggml-base-q5_1.bin)，仅在 59,707,625 字节和 SHA-256 均匹配后原子写入 Application Support。语音页可查看状态、手动重试。Base 就绪后下句开始使用。

build-523 的 IPA 有 137,800,038 字节。构建时采用仓库已有的 iOS 角色清单、纹理和模型，不再用网页原图和重复模型覆盖它们。按旧包目录估计省约 25.6 MB，权重压缩后约 29.8 MB，加推理库之前约 142 MB。目标是整包低于 150 MB，实际值以新构建为准。

## 接入与验收

聊天页的单次麦克风由 NearEar 申请录音权限，音频通过 AVAudioConverter 转 16 kHz 单声道 PCM16，仅在内存保存。再次点麦克风或录满 30 秒后释放录音会话，串行队列加载模型、转浮点并按中文整段识别。取消、换会话、手改草稿均不得覆盖新输入。识别结束只回填文字，手动发送。单次听写不向 Apple 或伶鹊上传。连续输入从麦克风长按菜单、加号菜单或快捷指令开启，默认本地断句。按 16 kHz PCM 能量检测起音，保留前 240 ms，累计至少 180 ms 有声，停顿 720 ms 或满 14 秒分段，推理期间仍收音。连发按句自动发送，点麦克风时补齐末句，切换会话时丢弃旧录音。需要 Apple 识别或伶鹊回退时在语音页打开系统识别。

- 飞行模式、允许麦克风但拒绝系统语音识别，首次启动就能听写。测试短句、已有草稿、蓝牙、无声、30 秒截停。
- 推理时取消并立即开始下一段，或切换会话、编辑输入，不出现上一轮文字。录音失败、模型缺失或空结果应有具体提示。
- 连续语音、朗读、后台任务和通话中断后重新录音另测。Windows CLI 的普通话样本只验证模型与推理库，不能替代 iPhone 麦克风和性能测试。
