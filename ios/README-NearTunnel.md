# Near 本机直连

目标是在 iOS 27 及以上的同一台 iPhone 上完成配对、建立回环、准备开发者服务和前台操控。用户不需要电脑中继、导入电脑配对文件或另装 VPN。开发者模式、系统授权和合规签名仍然必需。真机结果以当前重签安装包为准。

## build-537 / 540 在 5G 下显示状态 3，VPN 图标很快消失

保留现有配对，先在系统设置里**连上一张 Wi-Fi 网络**，也可试另一台手机的热点。只打开 Wi-Fi 开关不够。回 Near 重新连接即可，无需电脑。

build-540（e8067ab）的 NearTunnelPanel.swift 第 471–490、579–584 行依次探测 49152、62078，每个端口最多休眠 30 次，每次 50 ms。都不通时第 514 行先记录 VPN 状态，第 357 行的 defer 随后调用 finish，主 App 在第 331 行主动请求停止 VPN。这能解释 3.18 秒和图标消失。仅凭图标无法确认系统是否也在断开，或手机上哪个服务在监听。

本次修改保留第一轮时限。首选 RemotePairing 端口超时、没有配对端口接通且未检测到本地网络权限被拒时，在同一条 VPN 上只补测首选端口一次，最长再等 3 秒。没有动态公告时两次首测加一次补测的等待预算约 6 秒。明确拒绝连接时不重复试该端口。结束或取消后仍关闭本次 VPN。

[LocalDevVPN 的 iOS 27.0 实测](https://github.com/jkcoxson/LocalDevVPN/issues/31)记录了纯蜂窝下 VPN 已连接但虚拟地址不通。[Poki 的记录](https://github.com/JosssphZhou/poki/blob/main/docs/ios-loopback.md#cellular-connections-and-automation)也有类似现象。现有证据无法确认所有 iOS 27、运营商和机型的表现相同。Near 仍会在蜂窝网络尝试连接。

### 看懂断开记录

高级诊断和「复制连接诊断」带有构建提交号和本次编号。两端用同一系统运行时间计算相对毫秒数。NearTunnel 只往配置指定的 App Group（默认 group.com.near.app.WQ）的 near-tunnel-stages.json 写入阶段、错误域和码、汇总计数。若看不到记录，可在「设置 → 引擎 → 运行日志」导出，按编号对照主 App 的 vpn 与扩展的 NearTunnel。

- 主 App 记录请求停止前的 VPN 状态及原因。若已观察到 VPN 先行断开或正在断开，不重复发停止请求。收到系统的 [stopTunnel](https://developer.apple.com/documentation/networkextension/nepackettunnelprovider/stoptunnel%28with%3Acompletionhandler%3A%29) 回调时，扩展写入 NEProviderStopReason。用户或应用请求这类原因码本身无法区分来源，要看主 App 的调用时间。
- [stopVPNTunnel](https://developer.apple.com/documentation/networkextension/nevpnconnection/stopvpntunnel%28%29) 异步返回。主 App 等状态变为已断开或无效后，再查 [fetchLastDisconnectError](https://developer.apple.com/documentation/networkextension/nevpnconnection/fetchlastdisconnecterror%28completionhandler%3A%29)。系统只给最近错误，没有启动编号。无错误码、未确认断开、回调超时分别显示。缺失扩展结束记录不能单独证明崩溃。
- 扩展等 setTunnelNetworkSettings 成功、挂上读取才调用启动完成回调。失败时记录错误域和码，8 秒未回调记 NearTunnel.Settings -1001。[readPackets](https://developer.apple.com/documentation/networkextension/nepackettunnelflow/readpackets%28completionhandler%3A%29) 没有错误参数，分别看回调次数、空批次和包数。扩展主动取消时区分写回失败（NearTunnel.Loopback 1）与达到时限。

### 在手机上定位故障

同一台手机分别在纯蜂窝、接入 Wi-Fi 后点「高级诊断 → 测试 VPN 端口」。每轮结束后先「复制连接诊断」，再开始下一轮。对照各自的编号查看 Bonjour 是否公告了新端口、VPN 配置与状态、各端口实际用时、系统错误和扩展计数。可再切回蜂窝重测。不要删除配对。

- Swift 探测用 [requiredLocalEndpoint](https://developer.apple.com/documentation/network/nwparameters/requiredlocalendpoint) 绑定 10.7.0.2，正式连接在 Native/Reach.rs 用同一源地址。都只连接 10.7.0.1。[路径接口类型](https://developer.apple.com/documentation/network/nwpath/usesinterfacetype(_:))可能包含 VPN 底层的物理网络，不能单凭「蜂窝」「其他」判断绕过或命中了 VPN。
- 先看同编号的设置完成和读取启动记录。未取得扩展记录时计数未知。若已启动读取且收包为零，只能确认快照时没看到包。若有收包但反射为零，检查包族、端点、分片及首部校验。写回失败会停止隧道。
- SYN、SYN+ACK、RST 是通过校验的包的累计标志计数，包含重传以及这条路由上的其他 TCP 流量，不能归到单个端口。写回成功仅表示系统接受写入。以各次 TCP 结果判断端口是否接通。POSIX 61 表示连接被拒，可能没有监听者。限时内无应答无法判断监听状态。
- 10.7.0.1 是反射用的虚拟地址。扩展只把包写回本机，没有在这个地址启动服务器。配对记录和 Bonjour 公告都不能证明服务正在接受连接。仅 62078 通时只能说明 lockdown 端口可达。正式连接要先接通 RemotePairing（本机公告端口或默认 49152），通过验签再协商第二端口，建立 TLS-PSK 通道后才得到 RSD 的地址和端口。按 RSD 的服务目录判断是否需要镜像。首轮 TCP 不通时，尚未走到这一步。

## 从 build-535 升级

旧版在 VPN 状态 3 之后还要等指令 7 回包，后续端口也依赖指令 3 和 4。空回包会让程序在发起 TCP 之前退出。截图中的共享记录是扩展阶段日志，不能据此判断配对凭据丢失或空回包的系统原因。升级后先保留原配对，直接点「连接本机并开启屏幕会话」。

- 按 [Poki 回环设计](https://github.com/JosssphZhou/poki/blob/4c3b0142964e7cf15f2a33d5f116831b3b387bfc/docs/ios-loopback.md)实现。接口 10.7.0.2/32，仅包含 10.7.0.1/32，排除默认路由，MTU 1500。无 DNS、IPv6 或代理配置。只反射该方向的无分片 IPv4 TCP，校验包长和两个首部长度，不限制动态端口。交换地址保留端口、负载和校验和。批量写回失败时终止隧道，不记包内容。
- 仅在用户主动启动时生效。反射规则对这条路由上的所有 TCP 端口生效。扩展在诊断模式 90 秒、直连模式 960 秒兜底停止。主程序正常结束会主动断开 VPN，其他 VPN 可能需要自行恢复。
- 高级诊断会实测 Bonjour 本机端口、49152 和 62078，展示各项结果。只有 TCP 真正连接才算回环可达。仅 lockdown 62078 可达时不能操控。正式连接还要配对验签、建立 RSD、连接截图服务并核对活动屏幕。HID 不可用时单独提示。
- 连接不依赖扩展消息或共享文件。高级诊断和日志按同一个编号关联两端。仅扩展写入最近 96 条阶段记录。钥匙串检查只查询条目是否可见，扩展不取出配对密钥。配对记录保存在仅本机解锁后可用的钥匙串内。

## 全能签和其他重签工具需要的材料

标准安装包有三个可执行目标。一个有效的签名证书及其配套私钥可以共用，前提是三份描述文件都授权该证书，属于同一团队，使用同一 App ID 前缀，且均允许这台设备安装。向团队管理员申请下面的配置。表中 `B` 为主应用的实际 Bundle ID，`P` 为描述文件的 ApplicationIdentifierPrefix（不带句点），`G` 为团队分给 Near 的专用 App Group。

| 目标 | 独立显式 App ID 的 Bundle ID 部分 | App Groups | Network Extensions | 签名中的钥匙串组，按顺序 |
| --- | --- | --- | --- | --- |
| Near | `B` | `G` | `packet-tunnel-provider` | `P.B`、`P.com.near.app.NearPair` |
| NearTunnel | 例如 `B.NearTunnel` | `G` | `packet-tunnel-provider` | `P.B.NearTunnel`、`P.com.near.app.NearPair` |
| NearWidget | 例如 `B.NearWidget` | `G` | 无 | 仅自身默认权限 |

两个扩展的实际后缀可以不同，首个钥匙串组也要随之调整。主应用和隧道的描述文件若允许 `P.*`，便可在签名中填入上述具体钥匙串组。前缀从 App ID 取，不能按 Team ID 猜。描述文件只规定授权范围，实际签名仍要逐项声明。参见 Apple [TN3125](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles)、[App Groups](https://developer.apple.com/documentation/xcode/configuring-app-groups) 和 [Network Extensions](https://developer.apple.com/documentation/xcode/configuring-network-extensions)。

只有主应用的显式描述文件时，即使其中允许 Packet Tunnel，也不能用它给两个不同 ID 的扩展授权。只改主包名、复用同一文件或移除扩展，都无法交付完整功能。需要能逐目标设置描述文件、实际权限和包名的签名工具。全能签的具体版本和选项以导出的已签包为准。不要在群里发送私钥、证书密码或配对记录。

### 生成本地配置

命令从仓库根目录运行。常规 CI 继续用 `ios/project.yml` 和原有默认值。以下命令只读取描述文件的 XML，不读取 p12，不会签名或安装。将示例路径和组名换成团队分配的值，避免选择与其他应用共用的组。主应用会将状态和会话摘要写入该组，供小组件读取。

```sh
# 只有主应用文件时可先诊断，缺少扩展文件会报告并返回非零，不产生半成品。
python scripts/prepare_near_signing.py --app App.mobileprovision --group group.example.near

# 三份材料齐全后生成本地设置。输出目录须为新目录，已加入忽略列表。
python scripts/prepare_near_signing.py --app App.mobileprovision --tunnel Tunnel.mobileprovision --widget Widget.mobileprovision --group group.example.near --out ios/Signing.local
```

- **从源码构建**　在 `ios` 里用 `xcodegen generate --spec project-signing.yml`，再按下文准备依赖、构建。该入口按 [XcodeGen include 规则](https://github.com/yonaskolb/XcodeGen/blob/master/Docs/ProjectSpec.md#include) 覆盖三个目标的包名、Info.plist 和权限文件。默认构建仍关闭签名，重新执行 `xcodegen generate` 即恢复默认工程。切换配置请保留原目录备份，重新从最新源码生成。
- **重签 CI 未签名包**　在第二条生成命令末尾加 `--ipa Near-unsigned.ipa`，使用新目录中的 `Near-configured-unsigned.ipa`。脚本只改三个 Info.plist，保留原包和二进制。build-537 和 539 的小组件仍写死旧组，脚本会拒绝这些旧包，需要含本次适配的构建。
- **签名**　给每个目标选择对应的原始描述文件和生成的同名 `.entitlements`，核对三个 ID，签好内嵌框架和扩展后最后签主应用。通配符、全部白名单和其他应用的权限都不应直接抄入签名。输出目录不包含描述文件或私钥。
- **核验**　运行 `python scripts/check_tunnel_signing.py --full Near-signed.ipa`，再与生成时打印的三个 ID 和组名逐一核对。完整模式要求三目标、专用共享组、最小权限、未过期的描述文件、共同的候选证书和可用设备交集。该检查不能证明实际使用的证书可信或当前手机属于交集，也不验证 CMS 签名、证书链、撤销状态或 DER-only 权限。回归测试用 `python scripts/test_near_signing.py`，仅使用合成数据。

### 旧包和手机证据

主应用可在自身钥匙串保存配对。VPN [状态 3](https://developer.apple.com/documentation/networkextension/nevpnstatus/connected) 只表示已连接，不能证明共享日志、扩展读取配对条目或 TCP 端口可达。未签名原包也无法说明手机上用了哪个签名选项。新版「高级诊断」显示三个已安装包声明的 ID 和组名。另看同一编号的共享记录及「扩展可见配对条目」。只有手机重签后的成品才能复核当时的描述文件和签名。换主包名可能会作为另一个应用安装，保留原安装及数据直至验证完毕。

## 发布侧重签核对

1. 三个显式 App ID 属于同一团队。扩展 ID 以主应用 ID 加点开头，保留两个 .appex、各自的扩展点和隧道入口类。主应用和隧道的描述文件及实际签名都授权 packet-tunnel-provider。先签扩展，最后签主应用。
2. 主应用、隧道、小组件的 App Group 和 Info.plist 中的 NearTunnelGroup 默认为 `group.com.near.app.WQ`。改组时同步三个 Info.plist 与签名。缺少共享组会影响隧道日志和小组件同步。
3. 两端的 keychain-access-groups 首项各自保留原有 App ID，第二项均为 `$(AppIdentifierPrefix)com.near.app.NearPair`，前缀要展开为实际 App ID 前缀。小组件不加入 NearPair。旧条目在主应用内尝试原位迁移，共享权限不足时保留原记录。若签名团队或主应用 ID 改变，旧钥匙串可能无法访问。
4. 从仓库根运行 `python scripts/check_tunnel_signing.py` 检查源码。新版成品用上面的 `--full` 模式。排查旧包用 `python scripts/check_tunnel_signing.py Near-signed.ipa`，只核对主应用和隧道的扩展点、入口类、两个 Mach-O 的 XML entitlements、嵌入描述文件和 Info.plist，跳过日期及共同证书、设备交集检查。未签名包应报缺少描述文件。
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
