# 离线中文听写与连续输入

## 选型与体积

| 方案 | 包内成本、授权与取舍 |
| --- | --- |
| [whisper.cpp v1.8.3](https://github.com/ggml-org/whisper.cpp/tree/v1.8.3) + [多语种 tiny Q5_1](https://huggingface.co/ggerganov/whisper.cpp/blob/main/ggml-tiny-q5_1.bin) | 离线备用。权重 32,152,673 字节，CPU + Accelerate，分段识别。推理库和 [Whisper 权重](https://github.com/openai/whisper/blob/v20250625/LICENSE) 均为 MIT，两个许可随包分发。中文短句优先，专名、口音和噪声需实测。 |
| [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) + [中文流式 Zipformer CTC int8](https://github.com/k2-fsa/sherpa-onnx/releases/tag/asr-models) | 2025-04-01 small 模型压缩档约 21.3 MB，另需 ONNX Runtime。框架为 Apache-2.0，需另核权重和词表再分发许可。可作后续流式方案。 |
| [Apple SpeechAnalyzer](https://developer.apple.com/documentation/speech/bringing-advanced-speech-to-text-capabilities-to-your-app) | iOS 26 起优先使用系统端侧实时中文转写，应用无须带权重。中文资源可用性和首次下载由系统管理，无法覆盖 iOS 16 和首次打开即断网的情况。 |

模型不入 Git。构建工作流在生成工程前执行 `scripts/prepare_offline_asr.sh`，下载指定版本源码、模型、许可并校验 SHA-256，交叉编译 iOS 16 arm64 静态库。下载或校验失败则构建失败。成品再校验包内权重和许可。内置 Tiny 保证首次离线可用。打开聊天页检查系统中文资源，首次本地听写时按需由 Apple 准备。资源就绪后下次录音使用 SpeechAnalyzer。无法使用系统方案时保留已装的多语种 Base Q5_1 或内置 Tiny。语音页在不支持系统模型的设备上提供 Wi-Fi 下载备用 Base，校验长度 59,707,625 字节及 SHA-256。

build-528 的 IPA 为 142,577,978 字节。实时转写使用系统资源，没有新增随包权重。目标仍为低于 150 MB，实际值待构建核对。

## 接入与验收

单发按麦克风开始，实时更新草稿，再次点按或满 30 秒后收尾，由用户确认发送。连续听写开启后自动发送定稿，按停时处理末句。系统转写用渐进式结果，临时文本停更且有静音时请求定稿。切换会话或取消时丢弃旧结果。

备用 Whisper 按 16 kHz 单声道 PCM 能量检测起音，保留前 240 ms，累计至少 180 ms 有声。单发停顿 480 ms 或满 6 秒更新草稿，连发停顿 720 ms 或满 14 秒分段。单发和默认连发均在本机识别。只有用户允许在线连续识别时，连发才走原来的系统识别或伶鹊通道。

运行日志用 [asr] 标出实际模型、首段出字、定稿、录音时长、停止后的收尾耗时及结束状态，不记录识别正文。build-528 的 6.067 秒包含录音，不能单独当作推理时间。

- 飞行模式、允许麦克风但拒绝系统语音识别，首次启动就能听写。测试短句、已有草稿、蓝牙、无声、30 秒截停。
- 推理时取消并立即开始下一段，或切换会话、编辑输入，不出现上一轮文字。录音失败、模型缺失或空结果应有具体提示。
- 连续语音、朗读、后台任务和通话中断后重新录音另测。Windows CLI 的普通话样本只验证模型与推理库，不能替代 iPhone 麦克风和性能测试。
