# Near 本机操控引擎 · 本机直连验收版

真机默认使用自研直连。旧服务和旧配对页面不参与编译，没有旧端口探测或回退。尚未完成 Xcode 链接、签名及真机验证。设置页顶部机型和系统版本来自 UIDevice，直连成功提示中的点尺寸经过 CoreDevice 显示信息校验。

## 已接入的文件

- Near 嵌入 NearTunnel.appex。扩展编译 NearTunnel 目录和 Shared/NearTunnelTrace.swift，使用 NetworkExtension，不链接 Node 或 Widget。
- `Near/Near.entitlements` 和 `NearTunnel/NearTunnel.entitlements` 都声明 `com.apple.developer.networking.networkextension = [packet-tunnel-provider]`。Near 原有 App Group 保留。此配置使用 NETunnelProviderManager，不需要为了它另开 Personal VPN 的 allow-vpn。
- `NearTunnel/Info.plist` 指定扩展点 com.apple.networkextension.packet-tunnel 和主类 $(PRODUCT_MODULE_NAME).PacketTunnelProvider。
- `Near/PhoneControlPage.swift` 挂载 `Near/NearTunnelPanel.swift`。手动测试使用包内 NearTunnel.appex 的实际标识查找配置。禁用按需连接，不删除其他配置。
- `NearTunnel/PacketTunnelProvider.swift` 设置 10.7.0.2 和唯一目标 10.7.0.1/32。不设默认路由或 DNS。启动选项 nearProbe 打开 6 秒诊断窗口，仅测 49152。消息 1 只读就绪状态，不延长窗口。消息 2 读取一次握手观测并关闭窗口。直连模式单独启动。扩展在诊断模式 90 秒、直连模式 960 秒兜底退出。

## build-528 日志与复测

原包的扩展标识为 com.near.app.NearTunnel，入口为 NearTunnel.PacketTunnelProvider。主程序从内嵌扩展读取标识，重签后仍需核对两端的 Packet Tunnel 权限。主程序和扩展使用已有的 group.com.near.app.WQ 共享诊断文件，重签时两个描述文件都要支持该组。没有共享容器时按日志编号查系统日志。文件缺失本身不能证明扩展未启动。

| 主程序时间 | 旧日志能确认的现象 | 新版对照方法 |
| --- | --- | --- |
| 09:25:57.841 | 12 秒内轮询只看到状态 1，最近断开原因 NEVPNConnectionErrorDomain 12 | 对照状态通知、扩展入口、配置校验、网络设置起止与停止原因。网络设置 8 秒未回调会单独报错。 |
| 09:26:16.129 和 09:26:18.495 | 状态 3 后约 11 和 7 毫秒，指令 3 收到空回调 | 先用指令 7 校验本次启动编号，再发指令 3。对照主程序发送、扩展收到、扩展应答、主程序收到四个时间点。 |

新版导出文件尾部含最近 96 条扩展阶段记录。用同一编号对照主程序 [vpn] 和系统日志的 vpn 分类。指令 7 最多短暂重试三次，指令 3 和 4 仅在空回调时原样重试一次，重复授权不延长时限。指令 2 会取走结果，不能重放。状态 3 只表明系统报告连接成功。

## build-497 截图排查

**配对端口**　截图出现指令 2 说明当时已通过扩展存在性检查，系统曾报告连接成功。旧版将空回调和非 0/1 数据合并提示。旧扩展在会话尚未准备好或已结束时可能返回 nil，[系统发送或回传失败](https://developer.apple.com/documentation/networkextension/netunnelprovidersession/sendprovidermessage(_:responsehandler:))也会返回 nil。截图不足以判定哪一端失败。已核对 build-497 未签名产物中扩展及入口类存在，实际安装签名还需单独验证。

更新主程序和扩展后，请先断开 Near 的临时 VPN 再点「测试 VPN 端口」。记录界面的指令号、错误类型及 TCP 结果。若其他 VPN 正在使用，测试可能打断连接。测试结束后按需恢复。

| 分支 | 如何判断 |
| --- | --- |
| 会话一直未连接 | 核对扩展安装和两端签名权限，见下方第 3 步 |
| 指令 1 | 先确认扩展已启动、启用了诊断模式且窗口有效。仅明确报告启动中的情况会重试一次 |
| 指令 2 回 0 | 通信成功，扩展未看到握手。需要核对端口及服务状态 |
| 指令 2 回 1 | 还要同时满足 App 侧 TCP 已连接，才显示握手成功 |
| nil、超时或异常数据 | 分别检查扩展是否退出、消息是否卡住、主程序与扩展是否同一版本。指令 2 不重放 |

## 默认工程手工验收

1. 使用已开开发者模式、解锁的真机。分别在只开 5G、离线和 Wi-Fi 切换到 5G 时验证。测试可能取代现用 VPN。
2. 构建端在 ios 下执行 `xcodegen generate`，选择 Near scheme。现有 CI 使用 Xcode 26 和无签名构建。检查包内 `Payload/Near.app/PlugIns/NearTunnel.appex` 与 NearWidget.appex 同时存在。现有 CI 只检查主 Info.plist，未验证扩展或运行权限。
3. 主 App 和扩展分别注册显式 App ID，默认 com.near.app 与 com.near.app.NearTunnel。为两者开启 Network Extensions 的 Packet Tunnel，重新生成匹配同一团队的描述文件。若重签修改主 ID，扩展 ID 也必须使用新主 ID 加 .NearTunnel。逐个签扩展，最后签主 App。检查实际签名与 embedded.mobileprovision 的权限均含 packet-tunnel-provider。证书面板开关无法证明重签保留权限。
4. 在手机打开「设置 → 能力 → 操控手机 → 测试 VPN 端口」，允许 VPN 配置及系统请求的本地网络权限。观察 VPN、扩展就绪、TCP 分阶段提示。其他服务也可能占用该端口，成功不代表配对或 RSD 可用。拒绝授权、开发者模式关闭和端口变动都要检查，不能误报成功。
5. 测试完成或手动停止后检查 VPN 已断开，原有 VPN 可能需要手动恢复。再次测试应复用配置。卸载配置可在系统「通用 → VPN 与设备管理 → VPN」删除 Near 本机操控。整个运行过程不需要电脑中继。

Apple [TN3120](https://developer.apple.com/documentation/technotes/tn3120-expected-use-cases-for-network-extension-packet-tunnel-providers) 明确指出将包回注本机不属于预期用途。即使真机成功，也存在系统升级失效及上架审核风险。参考工程 README 同样未确认从未配对过的设备首次初始化可行。

## 默认真机工程

在 macOS 上进入 ios 目录执行以下命令。真机目标的预构建脚本通过锁文件编译 libnear_device.a，只有主 App 的 iphoneos 配置定义 NEAR_DIRECT 并导入 Native/NearDevice.h。project-direct.yml 保留为同一工程的兼容入口。

```sh
rustup target add aarch64-apple-ios
cargo test --manifest-path Native/Cargo.toml --locked --lib
xcodegen generate
```

### 连接与操控

1. 在「设置 → 隐私与安全性 → 开发者模式」打开开关，按系统提示重启并确认。回 Near 的「设置 → 操控手机」点「配对这台 iPhone」。`NearLocalServices` 通过 [DNS-SD LocalOnly](https://github.com/apple-oss-distributions/mDNSResponder/blob/main/mDNSShared/dns_sd.h) 向本机发布 `_remotepairing-pairable-host._tcp`，目标为 `localhost.`。`Native/Pair.rs` 仅监听 127.0.0.1 并核对连接双方。服务发布后查看系统邀请，iOS 27 及以上可打开开发者模式页查看临时的「与 Near 配对」入口。旧系统可能只有开关。需要验证码时回 Near 查看六位码，在系统界面输入。如有信任提示请核对后确认。发布最多等 3 秒，等待系统连接最多 20 秒，包含连接、握手和批准的原生请求上限为 60 秒。切换到设置期间 iOS 可能提前挂起 App。只有有效的对端记录可写入解锁时可读、本机专用的钥匙串。取消、锁屏或超时停止发布。删除本地记录不会撤销系统授权。
2. 点「连接本机并开启屏幕会话」。本机查找 `_remotepairing._tcp`，有多个候选或权限被拒时停止。无公告时只尝试本机诊断端口 49152。`Native/Reach.rs` 绑定隧道 10.7.0.2，仅连接 10.7.0.1。必须验证配对记录，再协商第二端口并由扩展放行。建立 TLS-PSK 隧道后按返回的 MTU 设置 MSS，通过 server_rsd_port 完成 RSD 握手。只读检查开发者支持镜像，缺失或无法确认则停止。系统是否会显示本机配对邀请、是否提供服务以及无 Wi-Fi 的全流程仍需真机验证。
3. 通过 com.apple.coredevice.deviceinfo 的 getdisplayinfo 校验唯一活动内屏、uniqueId、原生像素和方向。Native/Input.rs 预热 Universal HID，按屏幕 ID 匹配触摸面，复用同一连接串行发送按下和抬起。Native/Capture.rs 经 com.apple.coredevice.screencaptureservice 获取该屏幕的 PNG。NearDirectControl 核对 UIKit 点尺寸与原生比例并处理方向。字段未知或匹配不唯一时拒绝操作。
4. 只允许解锁且 Near 是唯一活动前台。返回聊天保留连接，离开活动前台、手动断开或满 15 分钟结束。本机验证、显示器、截图服务和 HID 在连接内复用。触控所需视频仅在本机接收并丢弃，预热失败时仍可截图和输入。截图前后校验屏幕，合并重叠请求，原向 PNG 直接落盘。点击、长按、滑动和普通文本框输入各消耗一个 30 秒内的一次性帧。整段滑动一次交给原生层，整段文字一次插入，不重放未知结果。
5. 在「本机耗时」复制报告。首次配对含人工确认，连接含发现、VPN、配对验证、RSD 和预热。截图总计含两次屏幕检查、传输、转向和写盘。手势总计含操作前检查和指定持续时间。每项显示最近一次、样本数、P50 和 P95，保留最近 60 次，含失败和取消。真机测量前没有延迟结论。

### 验收边界

- Rust 在 Windows 可执行 `cargo test --manifest-path Native/Cargo.toml --locked --lib` 和上述交叉构建。预检为文本检查。两者都不证明 Swift 可以在 Xcode 编译、系统服务可用或真机允许本机回注。
- 实机依次核对首次配对、拒绝、验证码、锁屏、钥匙串拒写、取消、IPv6-only、端口改变、镜像和服务缺失。检查退出后 Bonjour、VPN、钥匙串和重连状态。配对文件、验证码和密钥不得写入日志或配置。
- 在 Near 前台用无副作用的目标验证截图像素、旋转、坐标边缘、重复帧、离页、退后台、断线和触摸抬起。需核实真机是否返回所需的 active、uniqueId、nativeSize、nativeOrientation、currentOrientation 及触摸面名称。确认独立可靠的跨 App 前台 bundle 和锁屏信号后再扩大范围。各测 30 次冷连接、热点击和截图可用帧的中位数、P95 及失败率。
- 参考 Mobile Dive 的自配对设计和 RoamRun 的设备接口。协议依赖 [idevice 固定版本](https://github.com/mh-mobile/idevice/tree/89cdb2409643deabab99999286b4c4d091c7c068)（MIT，见 Native/idevice-license.txt），依赖版本见 Cargo.lock。隧道调用该库的原生 TLS-PSK 实现。为在 Windows 交叉构建，选用纯 Rust 的 rustcrypto 功能，间接依赖 rustls-rustcrypto 0.0.2-alpha。发布前仍需评审依赖、许可证清单、系统兼容性和分发风险。
