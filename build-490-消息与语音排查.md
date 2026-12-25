# build-490 消息与语音排查

定位基线为 e448977。以下行号指修改前的 ios/Near 源码。没有这次设备的原始回包和录音日志，能确定触发条件和代码结果，无法据此断言设备实际命中了哪一个服务错误。

## 消息显示

- ChatView.swift 1470–1479 仍给滚动视口顶部 24 pt 做渐隐。1709–1734 对助手正文只留横向 2 pt、纵向 4 pt，却裁切整层。4681–4707 的 BubbleShape 左上角用 24 pt 二次曲线，在 y=4 时边界 x≈8.4，正文有约 6.4 pt 落在外面。改 topInset 不能解除气泡内部裁切。
- ChatView.swift 1226–1275 按用户消息分轮。没有工具和思考时，只画最后一条非空回复。带工作过程时，早先正文被收进步骤，2479–2493 展开也只见首行摘要，末条只有附件时同样会隐藏前文。直播间走 plainRows，没有这条筛选。LazyVStack 以行 ID 加载，RichText → MessageMarkdown → MessageBlocks 的普通段落和标题按完整高度排版，没找到固定字数或行数上限。代码块去掉一个结尾换行，表格和代码可横滚。
- EngineChatService.swift 3332–3336 重连只取 attemptId 且清空缓存。核对本机 DSH 的 dsh-api-session-controller/lib/index.js 1691–1705 和 dsh-llm/lib/types/assistant-stream.js，activeAttempt.stream 已含未落盘的 text-chunks 和 reasoning-chunks。若重连前为“甲”，快照为“甲乙”，下一片为“丙”，原代码只递送“丙”。EngineEventReducer.swift 901–908 会把不相干的全量当重试，从而覆盖旧文。直接把所有重试拼接又会产生重文。
- EngineHistory.swift 61–90、156–172 用 maxMessages 和排他的 beforeSeq 分页，保留 records。DSH paginate 按消息计数，单页事件数可以超过 2,000。EngineEventReducer.swift 246、280–282 硬切事件，AppStore.swift 480、522 又清掉先到的实时数据、把缓存满当成没有上页。无 seq 的活字不在重放账本，翻页时会消失。turn/end 的 max-tokens 在 313、479 仅变成任务状态，属于引擎停止生成，客户端不能还原未生成的内容。

## 语音模型

| 环节 | build-490 可核实的行为和失败条件 |
| --- | --- |
| 设置和读取 | VoicePage.swift 54–73 与 VoiceAPI.swift 19–52 的键名一致。Keychain.swift 48–64 将读取失败和没有保存都返回 nil。三个服务共用一组字段，切换时沿用旧地址、Key 和音色，伶鹊默认地址也被写回编辑框。保存成功只表示写入成功。 |
| 入口 | VoicePage.swift 109–111 和 ChatView.swift 996–1000 都调 say(manual: true)。AppStore.swift 2477–2482 自动朗读只在后台且开关打开时发起。离线样本和系统直读不走模型。 |
| HTTP | NearSystemAbility.swift 661–714 对填入的域名或 /v1 原样 POST，没补合成路径。已有 Bearer 前缀时又加一次。MiniMax 未填音色发固定的 nearling01，无法保证当前账号可用。请求超时 12 秒，另有 15 秒硬取消。 |
| 回包 | 705–725 丢弃非 2xx 的错误体。MiniMax 即使 HTTP 200 也可能 base_resp.status_code 非零，原来一律报格式无效。OpenAI 兼容端的 JSON 错误可能作为音频送播放器。 |
| 伶鹊 | 846–954 的 run-task、continue-task、finish-task 和二进制音频方向正确。4 秒首音、10 秒总时限会主动断开仍在出音的任务。task-failed 丢掉 error_message。 |
| 播放 | 516–555、748–835 先协调麦克风，再激活 AVAudioSession、AVAudioPlayer 解码播放并测电平。模型失败会改念系统音色，系统启动通知覆盖原提示。前 2.5 秒静音也会被提前判失败。删系统音色不会修复上述任何环节。 |

接口依据见 [OpenAI Speech](https://developers.openai.com/api/docs/guides/text-to-speech)、[MiniMax 同步语音合成](https://platform.minimax.cn/docs/api-reference/speech-t2a-http)、[伶鹊实时语音合成](https://help.aliyun.com/zh/ccs/voice-studio/developer-reference/real-time-speech-synthesis-websocket-api-reference)。

## 连续语音

- Intents.swift 78–109 在启动时明确要求打开 App，RootView.swift 365–376 又等场景 active。停止原已声明后台模式。NearApp.init 和 AppStore 的引擎订阅不依赖场景激活。iOS 18 起沿用 [AudioRecordingIntent 要求的实时活动](https://developer.apple.com/documentation/appintents/audiorecordingintent)，由 VoiceActivity 管理，不能因为不跳前台就去掉录音指示。
- NearEar.swift 283–320 在尾句等最终结果期间 detach，最长等 3 秒，再额外等 0.2 秒。音频引擎仍跑，但此时下一句的开头没有投递给识别器。AppStore.swift 2173–2232 已有逐句排队和回执，切会话会清队。

## 修复结果

| 路径 | 修改后的行为 |
| --- | --- |
| 气泡和分享 | ChatView 的 messageLayer 去掉视口渐隐。圆角只裁用户气泡的背景。无工作步骤时按顺序显示所有回复，有步骤时展开和收起均能读到每条完整正文和对应附件。长按菜单保留 14 行预览。另查到旧版分享 PNG 也用了这个限制，现在按全文测高并调整倍率，超过 12,000 点时明确提示改用复制，避免生成残图或超大位图。 |
| 实时和重连 | EngineChatService.restoreLiveAttempt 按块恢复快照、轮次和步骤，接回后续增量，仍以全量交给 reducer。历史重放按 startedAfterSeq 排入未落盘的快照，每步只留一份。缺少轮次或步骤的旧记录按 seq 隔离。 |
| 历史和输出上限 | AppStore 在切会话时清空，首屏回包时合并先到的实时事件和待确认输入。EngineHistory 对非法 records 报错。继续翻页看 hasMore 和游标是否推进，顶部可手动加载。去掉事件硬切，静默事件和内部上下文丢弃不参与重放的负载。已加载的正文、工具结果和重放索引仍随翻页增长，长会话需测内存。max-tokens 在实时和历史中都留一行说明，不代发续写。 |
| 保存和读取 | VoicePage 按服务分开编辑。NearVoiceConfig 保留旧键所属服务，其他服务写独立键。Key 用安全输入框，保存前清理空白和已有 Bearer 前缀。钥匙串读取失败显示 OSStatus，禁止把读失败的空字段保存回去。试听先保存，再从相同入口读取。 |
| HTTP 请求 | 域名和版本根路径补齐 /v1/audio/speech 或 /v1/t2a_v2，完整自定义路径及查询参数保留。OpenAI 兼容地址留空仍用系统音色。MiniMax 空地址用国内官方接口，要求填写自己可用的 voice_id。每次请求允许 60 秒网络等待，取消原来的 15 秒硬切。长文本优先在句界分段，逐段合成播放，取消时清掉后续段落。 |
| HTTP 解码 | HTTP 错误读取服务端错误字段，MiniMax 优先检查 base_resp.status_code 和 status_msg，再严格解十六进制。OpenAI 兼容接口支持音频字节及常见 JSON Base64 包装。空数据、网页、无音频的 JSON 分别报错。响应解析在网络回调执行，主线程校验朗读代次后播放。 |
| 伶鹊 | 默认 wss 地址验证音色 UUID，保留双工事件顺序及 MP3 二进制帧，去掉部分音色不支持的可选 Markdown 过滤参数。按启动、首音、后续数据分别检测 30 秒无进展，收到音频续时。task-failed 显示脱敏错误代码和原因，取消后旧连接不能启动播放。 |
| 输出和诊断 | 试听、长按朗读、自动播报走 NearSpeaker.say。前两者配置模型后失败直接显示原因，后台自动播报仍允许系统回退，模型结果单独保留在设置页。区分收音冲突、会话激活、解码、播放器启动、无电平和输出设备。取消仅凭开头静音 2.5 秒中断的判断。电平只能证明播放器有信号。 |
| 快捷指令 | 启动、停止都声明 background，openAppWhenRun 为 false。移除等待 active 和打开 App 的拒绝。保留预授权、引擎、草稿、目标会话及实时活动检查。启动后最多等 2 秒确认输入 tap 收到非空缓冲。取消、失败、停录和关闭活动都收尾，用录音 ID 隔离迟到回调。 |
| 连发 | 上一句 endAudio 前，将 tap 原子切到下一句的 Speech 请求，等待 final 期间继续接收 PCM，云端备用数据也按代次区分。保留同一音频引擎，去掉句间固定延时。仍按 prompt 回执串行发送，最多积压 8 句，溢出会告知未发送。为防自录，扬声器朗读期间仍会暂停识别投递，播放后继续。 |

## 验证记录

- 本机 Node 直接调用已安装 DSH 的 paginate 和 pageRecords。合成 30 条回复，每条后接 70 个上下文事件，共 2,130 条记录。原 suffix(2000) 剩 28 条回复。按最小 seq 继续取上一页，拼回记录与输入完全一致。另用 AssistantStreamAccumulator 实测快照为“甲乙”，追加“丙”得到“甲乙丙”。以上验证的是引擎数据和旧逻辑的触发条件。
- 原版 node tools/preflight.mjs 共 54 项，最终输出「全部通过，可以推」。初次运行的两处报错为 VoiceAPI.swift 的「第 159 行: 遇到 ']'，栈顶是 '('(第 159 行)」及「第 10 行: 顶格的 '{' 一直没闭合」。调整脱敏正则中检查器误读的引号后两项通过。未修改预检或任何检查断言。
- Tree-sitter 对改动的 Swift 文件做语法解析。另查启动和停止两条 Intent、首帧确认、实时活动收尾、翻页及语音入口。新增 Swift 自检覆盖翻页保留活字、落盘不重、输出上限、HTTP 路径与鉴权、二进制及十六进制解码、业务错误脱敏和长文本分段。超过 2,000 条事件的自检仅在 DEBUG 下运行。此机无 Swift 编译器和 iOS SDK，新增 Swift 自检尚未实际执行。

## 构建后真机验收

1. 两个主题各查短文本左上首字、长段落末行、代码、表格、连续两条回答、末条只有附件。开合步骤、翻上页、断线重连，检查正文次序和复制结果，再试分享 15 行以上的长图。
2. 三种服务分别保存后重进，再点试听、长按朗读、后台收回复。检查服务切换不串字段，真 Key 不进日志。错误 Key、错误音色、错误路径和长文本各试一次。对照设置页结果和 tts 的 HTTP 状态、字节、解码、路由、电平，确认实际听到所选音色。
3. iOS 18 及以上预授权后，在其他 App、锁屏、冷启动三种场景分别用 Siri 和快捷指令启停。检查 near 没抢前台，实时活动和麦克风指示出现，asr 记录首帧，连说三句到同一会话、各发一次。检查播放结束续听、停止后不再收音、启动中取消、关闭实时活动、无权限和通话占用。旧系统或系统拒绝时返回原因，不强行打开 near。

未使用用户凭据发起线上合成。当前未编译、未打包、未做真机播放或锁屏录音验证。
