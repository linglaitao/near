# Near 本机操控引擎 · 本机直连验收版

默认工程继续使用 iCTRL 和原来的 VPN 端口诊断。可选的真机工程另有本机配对和限时直连入口。尚未完成 Xcode 链接、签名及真机验证。设置页顶部机型和系统版本来自 UIDevice，直连成功提示中的点尺寸经过 CoreDevice 显示信息校验。

## 已接入的文件

- `project.yml` 让 Near 依赖并嵌入 NearTunnel.appex。扩展仅编译 NearTunnel 目录，使用 NetworkExtension，不链接 Node 或 Widget。
- `Near/Near.entitlements` 和 `NearTunnel/NearTunnel.entitlements` 都声明 `com.apple.developer.networking.networkextension = [packet-tunnel-provider]`。Near 原有 App Group 保留。此配置使用 NETunnelProviderManager，不需要为了它另开 Personal VPN 的 allow-vpn。
- `NearTunnel/Info.plist` 指定扩展点 com.apple.networkextension.packet-tunnel 和主类 $(PRODUCT_MODULE_NAME).PacketTunnelProvider。
- `Near/PhoneControlPage.swift` 挂载 `Near/NearTunnelPanel.swift`。手动测试使用包内 NearTunnel.appex 的实际标识查找配置。禁用按需连接，不删除其他配置。
- `NearTunnel/PacketTunnelProvider.swift` 设置 10.7.0.2 和唯一目标 10.7.0.1/32。不设默认路由或 DNS。启动选项 nearProbe 打开 6 秒诊断窗口，仅测 49152。消息 1 只读就绪状态，不延长窗口。消息 2 读取一次握手观测并关闭窗口。直连模式单独启动。扩展 90 秒兜底退出。

## build-497 截图排查

**控制服务**　Near 通过 iCTRL 客户端连到 127.0.0.1:8200。内置引擎和本地 MCP 都不会监听这个控制端口。出现 -1004 时，先确认目标 iPhone 已单独安装并启动 iCTRLUITests-Runner，或在 iCTRL 点 Start Server。只安装 Near 不会安装运行器。确认服务运行后回 Near 点「测试控制服务」。地址为回环时，运行器必须在同一部手机上。连接尚未建立时保留原配对，暂不重新配对。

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

1. 使用已开开发者模式、解锁且连接可信 Wi-Fi 的 iOS 27 真机。先断开正在使用的 VPN，测试可能取代它。若局域网本身使用 10.7.0.1，先换网络。
2. 构建端在 ios 下执行 `xcodegen generate`，选择 Near scheme。现有 CI 使用 Xcode 26 和无签名构建。检查包内 `Payload/Near.app/PlugIns/NearTunnel.appex` 与 NearWidget.appex 同时存在。现有 CI 只检查主 Info.plist，未验证扩展或运行权限。
3. 主 App 和扩展分别注册显式 App ID，默认 com.near.app 与 com.near.app.NearTunnel。为两者开启 Network Extensions 的 Packet Tunnel，重新生成匹配同一团队的描述文件。若重签修改主 ID，扩展 ID 也必须使用新主 ID 加 .NearTunnel。逐个签扩展，最后签主 App。检查实际签名与 embedded.mobileprovision 的权限均含 packet-tunnel-provider。证书面板开关无法证明重签保留权限。
4. 在手机打开「设置 → 能力 → 操控手机 → 测试 VPN 端口」，允许 VPN 配置及系统请求的本地网络权限。无需输入 iCTRL 地址。观察 VPN、扩展就绪、TCP 分阶段提示。其他服务也可能占用该端口，成功不代表配对或 RSD 可用。拒绝授权、开发者模式关闭和端口变动都要检查，不能误报成功。
5. 测试完成、停止或离开页面后检查 VPN 已断开，原有 VPN 可能需要手动恢复。再次测试应复用配置。卸载配置可在系统「通用 → VPN 与设备管理 → VPN」删除 Near 本机操控。整个运行过程不需要电脑中继。

Apple [TN3120](https://developer.apple.com/documentation/technotes/tn3120-expected-use-cases-for-network-extension-packet-tunnel-providers) 明确指出将包回注本机不属于预期用途。即使真机成功，也存在系统升级失效及上架审核风险。参考工程 README 同样未确认从未配对过的设备首次初始化可行。

## 可选的直连工程

保持默认 CI 和 `project.yml` 不变。仅在 macOS 上为真机生成直连工程，进入 ios 目录后执行以下命令。静态库需位于下列 target 目录，若设置了 CARGO_TARGET_DIR 请显式指定。

```sh
rustup target add aarch64-apple-ios
IPHONEOS_DEPLOYMENT_TARGET=16.0 cargo build --manifest-path Native/Cargo.toml --target-dir Native/target --locked --release --target aarch64-apple-ios
xcodegen generate --spec project-direct.yml
```

`project-direct.yml` 继承原工程，仅主 App 定义 NEAR_DIRECT、导入 Native/NearDevice.h 并链接 libnear_device.a。完成验收后运行普通的 `xcodegen generate` 即可恢复默认工程。未增加模拟器库或自动签发流程。

### 连接与操控

1. 在设置的高级诊断里点「配对这台 iPhone」。NearSelfPair 读取 en0 的本机 IPv4，Native/Pair.rs 只监听这个地址并检查连接双方。Bonjour 发布 `_remotepairing-pairable-host._tcp`。到系统开发者模式界面批准 Near，出现验证码提示时回到 Near 查看六位码。切设置期间 iOS 可能提前挂起 App，接受连接及授权最长 75 秒。仅在获得有效对端记录后由 NearPairStore 写入解锁时可读、本机专用的 Keychain 条目。取消、锁屏、超时及离页停止发布。删除本地记录不会撤销系统授权。
2. 点「连接本机并切换到直连」。从 `_remotepairing._tcp` 找出地址属于本机的唯一动态端口。仅在临时 VPN 上连接 10.7.0.1。Native/Reach.rs 使用已有记录验证 RemotePairing，验证后协商第二端口，再由扩展放行。TLS-PSK 隧道按返回的 MTU 设置 MSS，连接返回的 server_rsd_port 完成 RsdHandshake。只读检查 Personalized 开发者镜像签名，缺失或无法确认会停止，不向 Apple 请求个性化签发。
3. 通过 com.apple.coredevice.deviceinfo 的 getdisplayinfo 校验唯一活动内屏、uniqueId、原生像素和方向。Native/Input.rs 预热 Universal HID，按屏幕 ID 匹配触摸面，复用同一连接串行发送按下和抬起。Native/Capture.rs 经 com.apple.coredevice.screencaptureservice 获取该屏幕的 PNG。NearDirectControl 核对 UIKit 点尺寸与原生比例并处理方向。字段未知或匹配不唯一时拒绝操作。
4. NearPhoneControl 统一分派 info、screen、screenshot、tap 和 launch。默认 NearICTRLBackend 保留旧配对与 JPEG 路径。直连仅在 Near 自身是唯一活动前台并已解锁时可用，离开设置页、退到后台、断开或 45 秒到期即结束。暂不支持直连启动其他 App。后端切换废弃旧帧。合并重叠截图，截图前必须能确认屏幕，前后不一致不给帧号。点击需在 30 秒内使用一次性帧。动作结果未知时禁止重发，必须用原后端重新截图核实。

### 验收边界

- Rust 在 Windows 可执行 `cargo test --manifest-path Native/Cargo.toml --locked --lib` 和上述交叉构建。预检为文本检查。两者都不证明 Swift 可以在 Xcode 编译、系统服务可用或真机允许本机回注。
- 实机依次核对首次配对、拒绝、验证码、锁屏、钥匙串拒写、取消、IPv6-only、端口改变、镜像和服务缺失。检查退出后 Bonjour、VPN、钥匙串和重连状态。配对文件、验证码和密钥不得写入日志或配置。
- 在 Near 前台用无副作用的目标验证截图像素、旋转、坐标边缘、重复帧、切后端、离页、断线和触摸抬起。需核实真机是否返回所需的 active、uniqueId、nativeSize、nativeOrientation、currentOrientation 及触摸面名称。确认独立可靠的跨 App 前台 bundle 和锁屏信号后再扩大范围。各测 30 次冷连接、热点击和截图可用帧的中位数、P95 及失败率。
- 参考 Mobile Dive 的自配对设计和 RoamRun 的设备接口。协议依赖 [idevice 固定版本](https://github.com/mh-mobile/idevice/tree/89cdb2409643deabab99999286b4c4d091c7c068)（MIT，见 Native/idevice-license.txt），依赖版本见 Cargo.lock。隧道调用该库的原生 TLS-PSK 实现。为在 Windows 交叉构建，选用纯 Rust 的 rustcrypto 功能，间接依赖 rustls-rustcrypto 0.0.2-alpha。发布前仍需评审依赖、许可证清单、系统兼容性和分发风险。
