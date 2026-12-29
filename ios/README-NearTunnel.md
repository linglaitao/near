# Near 本机直连

目标是在 iOS 27 及以上的同一台 iPhone 上完成配对、建立回环、准备开发者服务和前台操控。用户不需要电脑中继、导入电脑配对文件或另装 VPN。开发者模式、系统授权和合规签名仍然必需。真机结果以当前重签安装包为准。

## 从 build-535 升级

旧版在 VPN 状态 3 之后还要等指令 7 回包，后续端口也依赖指令 3 和 4。空回包会让程序在发起 TCP 之前退出。截图中的共享记录是扩展阶段日志，不能据此判断配对凭据丢失或空回包的系统原因。升级后先保留原配对，直接点「连接本机并开启屏幕会话」。

- 按 [Poki 回环设计](https://github.com/JosssphZhou/poki/blob/4c3b0142964e7cf15f2a33d5f116831b3b387bfc/docs/ios-loopback.md)实现。接口 10.7.0.2/32，仅包含 10.7.0.1/32，排除默认路由，MTU 1500。无 DNS、IPv6 或代理配置。只反射该方向的无分片 IPv4 TCP，校验包长和两个首部长度，不限制动态端口。交换地址保留端口、负载和校验和。批量写回失败时终止隧道，不记包内容。
- 仅在用户主动启动时生效。反射规则对这条路由上的所有 TCP 端口生效。扩展在诊断模式 90 秒、直连模式 960 秒兜底停止。主程序正常结束会主动断开 VPN，其他 VPN 可能需要自行恢复。
- 高级诊断会实测 Bonjour 本机端口、49152 和 62078，展示各项结果。只有 TCP 真正连接才算回环可达。仅 lockdown 62078 可达时不能操控。正式连接还要配对验签、建立 RSD、连接截图服务并核对活动屏幕。HID 不可用时单独提示。
- 连接不依赖扩展消息或共享文件。高级诊断和日志按同一个编号关联两端。仅扩展写入最近 96 条阶段记录。钥匙串检查只查询条目是否可见，扩展不取出配对密钥。配对记录保存在仅本机解锁后可用的钥匙串内。

## 发布侧重签核对

1. 两个显式 App ID 属于同一团队。扩展 ID 以主应用 ID 加点开头，保留 NearTunnel.appex、扩展点和入口类。两个描述文件及实际签名都授权 packet-tunnel-provider。先签扩展，最后签主应用。
2. 两端的 App Group 和 Info.plist 中的 NearTunnelGroup 默认为 `group.com.near.app.WQ`。若签名工具改组名，两端均须授权相同的新组，并在签名前同步这两个 Info.plist 的键。不要借用其他应用的组。缺少共享组只影响隧道日志。
3. 两端的 keychain-access-groups 首项各自保留原有 App ID，第二项均为 `$(AppIdentifierPrefix)com.near.app.NearPair`，前缀要展开为实际 App ID 前缀。小组件不加入 NearPair。旧条目在主应用内尝试原位迁移，共享权限不足时保留原记录。若签名团队或主应用 ID 改变，旧钥匙串可能无法访问。
4. 从仓库根运行 `python scripts/check_tunnel_signing.py` 检查源码。对重签成品运行 `python scripts/check_tunnel_signing.py Near-signed.ipa`，核对扩展点、入口类、两个 Mach-O 的 XML entitlements、嵌入描述文件和 Info.plist。未签名包应报缺少描述文件。该脚本不验证证书链、有效期或 CMS 签名，最终以设备安装和运行结果为准。
   - 复查 build-535 时，脚本只对 `NearBuildCommit=ae3b85a` 使用旧规则。该版日志组固定为 `group.com.near.app.WQ`，配对记录只在主应用钥匙串。新版才要求两端声明 `NearTunnelGroup` 和 `NearPair`。两个版本均需核对 App Group 和 Packet Tunnel 权限。
5. 手机上打开「操控手机 → 高级诊断」，在连接或端口测试后核对扩展是否读到配对条目，主应用是否读到本次扩展日志。若状态 3 后所有端口失败，检查开发者模式、Wi-Fi、其他 VPN 和同编号 NearTunnel 系统日志。若遇到 NEVPNConnectionErrorDomain 12，先检查扩展是否进入 startTunnel 及两端的 Packet Tunnel 权限。

Apple [TN3120](https://developer.apple.com/documentation/technotes/tn3120-expected-use-cases-for-network-extension-packet-tunnel-providers) 对将包回注本机有使用限制。需评估系统升级兼容性和分发风险。

## 默认真机工程

在 macOS 上进入 ios 目录执行以下命令。真机目标的预构建脚本通过锁文件编译 libnear_device.a，只有主 App 的 iphoneos 配置定义 NEAR_DIRECT 并导入 Native/NearDevice.h。project-direct.yml 保留为同一工程的兼容入口。

```sh
rustup target add aarch64-apple-ios
cargo test --manifest-path Native/Cargo.toml --locked --lib
xcodegen generate
```

### 连接与操控

1. 打开「设置 → 隐私与安全性 → 开发者模式」，按系统要求重启和确认。在 Near 点「配对这台 iPhone」，允许本地网络，30 秒内回开发者模式页点选 Near。首配广播 `_remotepairing-pairable-host._tcp`，局域网内可见临时主机，双栈监听仅接受同机连接。输入 Near 的六位码，按系统提示确认。握手总限时 60 秒。取消或锁屏后重新发起。删除本地记录不会撤销系统侧授权。
2. 点「连接本机并开启屏幕会话」。通过 LocalOnly 查询 `_remotepairing._tcp`。多个候选或权限被拒时停止。无公告时用 49152。仅绑定 10.7.0.2 连接 10.7.0.1，不拨打公告中的外部地址。按 [Mobile Dive](https://github.com/PallavAg/mobile-dive/blob/bef38f141ced1b81f2e3dc215d571140e64e5d50/iOS/Native/Reach.rs) 的顺序用已有记录验证，协商第二端口，建立 TLS-PSK 隧道，按返回的 MTU 设置 MSS 并用 server_rsd_port 完成 RSD 握手。
3. 按实际服务目录判定能力。缺少原生服务、镜像标志不完整且系统提供 cryptexd 时，点「安装开发者支持镜像并重连」并确认。触控降级时先断开再安装。首次从 [固定版本的镜像仓库](https://github.com/doronz88/DeveloperDiskImage/tree/d35005adb77a9912fcacda65873cd7f08fb72f7f/PersonalizedImages/Xcode_iOS_DDI_Cryptex) 下载约 21 MB。校验清单 SHA-256 和四项 SHA-384 后，用 idevice 为这台设备向 Apple 申请签名并由系统挂载。该库的 TSS 请求使用明文 HTTP，请在可信网络使用。挂载后重新验签并刷新 RSD。重启可能需要再次挂载，Apple 停签或系统不匹配时需更新固定版本。
4. [Poki 的原生服务路径](https://github.com/JosssphZhou/poki/blob/4c3b0142964e7cf15f2a33d5f116831b3b387bfc/native/ios-app/README.md)不启动 XCTest。Near 的 phone_info 短暂订阅 AX，仅读取方向和可用状态，不返回界面文字或执行 AX 动作。通过 com.apple.coredevice.deviceinfo 的 getdisplayinfo 校验唯一活动内屏、uniqueId、原生像素和方向。Native/Input.rs 预热 Universal HID，按屏幕 ID 匹配触摸面，复用同一连接串行发送按下和抬起。Native/Capture.rs 经 com.apple.coredevice.screencaptureservice 获取该屏幕的 PNG。NearDirectControl 核对 UIKit 点尺寸与原生比例并处理方向。字段未知或匹配不唯一时拒绝操作。
5. 只允许解锁且 Near 是唯一活动前台。返回聊天保留连接，离开活动前台、手动断开或满 15 分钟结束。本机验证、显示器、截图服务和 HID 在连接内复用。触控所需视频仅在本机接收并丢弃，预热失败时仍可截图和输入。截图前后校验屏幕，合并重叠请求，原向 PNG 直接落盘。点击、长按、滑动和普通文本框输入各消耗一个 30 秒内的一次性帧。整段滑动一次交给原生层，整段文字一次插入，不重放未知结果。
6. 在「本机耗时」复制报告。首次配对含人工确认，连接含发现、VPN、配对验证、RSD 和预热。截图总计含两次屏幕检查、传输、转向和写盘。手势总计含操作前检查和指定持续时间。每项显示最近一次、样本数、P50 和 P95，保留最近 60 次，含失败和取消。真机测量前没有延迟结论。

### 验收边界

- Rust 在 Windows 可执行 `cargo test --manifest-path Native/Cargo.toml --locked --lib` 和 `cargo check --manifest-path Native/Cargo.toml --locked --target aarch64-apple-ios`。macOS CI 用 `scripts/TestNearLoopback.swift` 直接测试反射函数。预检为文本检查。两者都不证明 Swift 可以在 Xcode 编译、系统服务可用或真机允许本机回注。
- 实机依次核对首次配对、拒绝、验证码、锁屏、钥匙串拒写、取消、IPv6-only、端口改变、镜像和服务缺失。检查退出后 Bonjour、VPN、钥匙串和重连状态。配对文件、验证码和密钥不得写入日志或配置。
- 在 Near 前台用无副作用的目标验证截图像素、旋转、坐标边缘、重复帧、离页、退后台、断线和触摸抬起。需核实真机是否返回所需的 active、uniqueId、nativeSize、nativeOrientation、currentOrientation 及触摸面名称。确认独立可靠的跨 App 前台 bundle 和锁屏信号后再扩大范围。各测 30 次冷连接、热点击和截图可用帧的中位数、P95 及失败率。
- 参考 Mobile Dive 的自配对设计和 RoamRun 的设备接口。协议依赖 [idevice 固定版本](https://github.com/mh-mobile/idevice/tree/89cdb2409643deabab99999286b4c4d091c7c068)（MIT，见 Native/idevice-license.txt），依赖版本见 Cargo.lock。隧道调用该库的原生 TLS-PSK 实现。为在 Windows 交叉构建，选用纯 Rust 的 rustcrypto 功能，间接依赖 rustls-rustcrypto 0.0.2-alpha。发布前仍需评审依赖、许可证清单、系统兼容性和分发风险。
