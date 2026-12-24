# Near 本机操控引擎 · 第一阶段

目标是在同一台 iPhone 上完成配对、操控和截图。当前只验证本机 VPN 和 TCP 传输。设置中的设备类型及 iOS 版本来自 UIDevice。没有读取 RSD 设备信息，也没有更改现有操控后端。

## 已接入的文件

- `project.yml` 让 Near 依赖并嵌入 NearTunnel.appex。扩展仅编译 NearTunnel 目录，使用 NetworkExtension，不链接 Node 或 Widget。
- `Near/Near.entitlements` 和 `NearTunnel/NearTunnel.entitlements` 都声明 `com.apple.developer.networking.networkextension = [packet-tunnel-provider]`。Near 原有 App Group 保留。此配置使用 NETunnelProviderManager，不需要为了它另开 Personal VPN 的 allow-vpn。
- `NearTunnel/Info.plist` 指定扩展点 com.apple.networkextension.packet-tunnel 和主类 $(PRODUCT_MODULE_NAME).PacketTunnelProvider。
- `Near/PhoneControlPage.swift` 挂载 `Near/NearTunnelPanel.swift`。每次手动测试只加载或创建自身 Bundle ID 加 .NearTunnel 的配置。禁用按需连接，不删除其他配置。
- `NearTunnel/PacketTunnelProvider.swift` 设置 10.7.0.2 和唯一目标 10.7.0.1/32。不设默认路由或 DNS。App 消息 1 开放 6 秒单条 TCP 握手，消息 2 读取 SYN-ACK 观测并关闭。仅允许 49152 及其对应客户端端口，不转发负载、分片或其他目标。交换地址不改变 IPv4 和 TCP 校验和。扩展 90 秒兜底退出。当前诊断策略不能直接承载后续配对数据。

## 手工验收

1. 使用已开开发者模式、解锁且连接可信 Wi-Fi 的 iOS 27 真机。先断开正在使用的 VPN，测试可能取代它。若局域网本身使用 10.7.0.1，先换网络。
2. 构建端在 ios 下执行 `xcodegen generate`，选择 Near scheme。现有 CI 使用 Xcode 26 和无签名构建。检查包内 `Payload/Near.app/PlugIns/NearTunnel.appex` 与 NearWidget.appex 同时存在。现有 CI 只检查主 Info.plist，未验证扩展或运行权限。
3. 主 App 和扩展分别注册显式 App ID，默认 com.near.app 与 com.near.app.NearTunnel。为两者开启 Network Extensions 的 Packet Tunnel，重新生成匹配同一团队的描述文件。若重签修改主 ID，扩展 ID 也必须使用新主 ID 加 .NearTunnel。逐个签扩展，最后签主 App。检查实际签名与 embedded.mobileprovision 的权限均含 packet-tunnel-provider。证书面板开关无法证明重签保留权限。
4. 在手机打开「设置 → 操控手机 → 测试本机连接」，允许 VPN 配置及系统请求的本地网络权限。无需输入 iCTRL 地址。观察 VPN、TCP 分阶段提示。只有 NWConnection 就绪且扩展看到反向 SYN-ACK 才显示成功。其他服务也可能占用该端口，成功不代表配对或 RSD 可用。拒绝授权、开发者模式关闭和端口变动都要检查，不能误报成功。
5. 测试完成、停止或离开页面后检查 VPN 已断开，原有 VPN 可能需要手动恢复。再次测试应复用配置。卸载配置可在系统「通用 → VPN 与设备管理 → VPN」删除 Near 本机操控。整个运行过程不需要电脑中继。

Apple [TN3120](https://developer.apple.com/documentation/technotes/tn3120-expected-use-cases-for-network-extension-packet-tunnel-providers) 明确指出将包回注本机不属于预期用途。即使真机成功，也存在系统升级失效及上架审核风险。参考工程 README 同样未确认从未配对过的设备首次初始化可行。

## 下一阶段文件规划（均未接入）

1. **配对**。新增 Near/NearSelfPair.swift、Near/NearPairStore.swift 和 Native/Pair.rs。参考 App/SelfPair.swift 和 Native/Pair.rs，主 App 的 Info.plist 增加 NSBonjourServices 下的 _remotepairing-pairable-host._tcp 和 _remotepairing._tcp，补充本地网络用途。仅用户主动开始才发布，验证连接两端均为本机，在系统开发者模式页面由机主批准。锁屏、取消和超时停止发布。配对材料放本机 Keychain，不写 VPN 配置、日志或 App Group。iCTRL 凭据不通用。
2. **RSD**。新增 Native/Cargo.toml、Native/Reach.rs、Near/NearDeviceLink.swift 和窄 C ABI。参考 FlightConnector、FlightDriver、Reach.rs，先从本机 Bonjour 记录确定配对端口，不能假定固定为 49152。扩展改成限时放行已确认的控制连接及验证后协商出的单条数据连接。通过 idevice 验证已有配对，建立 TLS-PSK 隧道，按协商 MTU 建适配器，使用返回的 server_rsd_port 做 RsdHandshake。失败要区分配对失效、隧道错误、服务缺失及开发者支持镜像未安装。先读 com.apple.coredevice.deviceinfo 并核对真实设备回包，再开放输入。
3. **操控与截图**。新增 Native/Input.rs、Native/Capture.rs 和 Near/NearDirectControl.swift。参考 Context.rs 预热并复用 UniversalHidServiceClient，按当前显示屏 ID、方向、点尺寸和比例换算触点，串行发送按下及释放。PhoneMove.swift 仅参考动作语义。Screen.rs 读屏幕姿态，静态截图参考 Vendor/RoamRun/RoamRunDevice/src/lib.rs 的 rr_device_screenshot，经 com.apple.coredevice.screencaptureservice 获取 PNG。保存时同步修改扩展名或实际转码。运行前检测开发者支持镜像，若需 Apple 个性化签发，明确告知用户并获准后再请求。
4. **切换后端**。在 Near/NearPhoneControl.swift 抽出 screen、screenshot 和 tap 的统一接口，先让 Near/NearICTRL.swift 作为旧适配器。原有调用在 NearPhoneControl 的 screen、screenshot 和动作分发中。保留锁屏、前台 bundle、点尺寸、帧号、截图前后校验和重叠请求合并。切后端作废旧帧，发出触摸后遇到超时不能自动重发。直连验收后移除 iCTRL 依赖。
5. **CI 与测速**。参考工程锁定 mh-mobile/idevice 的 89cdb2409643deabab99999286b4c4d091c7c068，需核对许可证、锁定 Cargo.lock、审查 TLS 依赖并构建 aarch64-apple-ios 静态库，仅主 App 链接。引入 iOS 27 专用 API 前核对 SDK，运行时判断无法解决旧 SDK 缺符号。真机分开测冷启动、热连接点击到回执、截图到可用帧各 30 次，记录中位数、P95 和失败率。未完成前不宣称提速。
