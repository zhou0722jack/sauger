# 手机助手

在 Sauger 窗口内短按悬浮球开始语音，再按一次停止。长按直接打开设置，拖动可移动悬浮球。设置关闭后悬浮球回到原窗口。切换到其他应用后，需要回到 Sauger 才能再次轻点悬浮球。

首次启动按系统状态依次请求麦克风、语音识别和通知权限。原生版还会尝试触发本地网络授权。启动不会保存或启用 VPN 配置，不会开始配对、选择文件或共享屏幕。每次开启语音都要核对窗格、聊天或 Bot、中转站和模型，再确认本机听写与整屏共享。离开 Sauger 后仍可能使用麦克风，处理和播报期间暂停转写。回到 Sauger 再点悬浮球，或从系统结束共享，均可停止。

## 模式与本机回环

两种模式均使用 iOS 27 的 ScreenCaptureKit 系统整屏选择器。确认选择并回到前台，收到有效画面后才开始听写。每条指令只向当前站点的所选模型发送转写文字和已同意共享的画面，可能包含通知和其他应用。请先关闭敏感页面。停止后不保留本次授权。

- **混合操控**是原生版新安装的默认模式。先长按悬浮球，完成本人设备的系统批准配对，允许本地网络并确认回环、开发者模式及开发者服务可用。关闭设置，短按开始，单独确认本次触控。只有配对、输入和本机竖屏画面就绪后才打开系统选屏。配对截图仅用于本机复核，不上传。请勿让模型处理密码、验证码、支付或系统确认。
- **仅共享**只看不控制，无需设备配对或回环。原来使用「系统共享」或手选图片的用户保留只看模式。要启用操控，请在原生版长按悬浮球选择「混合操控」，再短按并分别授权。切换模式不会自动开始。
- **中断和复核**。保持设备解锁、正向竖屏且只用本机单屏。系统选屏取消、共享撤销、连接或输入失效、切换聊天栏或中转站都会终止本次授权。操控时会核对画面时间、设备会话、尺寸、方向和可见内容，发出输入前重新取样，操作后还要有新画面。无法核实时停止，不重放动作、不改用配对截图。配对失败可复制诊断，或手动改为「仅共享」后重新开始。
- **本机回环**是独立开关。长按悬浮球后，手动打开并确认才会请求建立 Sauger 的连接。首次保存 VPN 配置还需要系统批准。按需连接关闭。启动、短按、配对、恢复、停止助手及关闭设置都不会自动启停 VPN。要断开 Sauger 回环，请手动关闭开关。系统也可能自行断开。
- 已经使用兼容的外部本机回环时，保持开关关闭即可。开关只显示 Sauger 的配置状态。检测到其他活动隧道或无法确认路由空闲时拒绝开启。iOS 不提供所有其他应用的配置清单，接口检查无法排除并发切换。首次创建并选择配置可能改变系统当前选用的 VPN。若 Sauger 已有配置被停用，请自行在系统设置中选择。遇到权限或配置错误，可在临时提示中复制错误。
- 内置扩展只将来自 `10.7.1.1`、发往 `10.7.0.1/32` 的 IPv4 TCP/UDP 数据包回送到本机。它不添加 DNS 或 IPv6 路由，排除默认路由。手机助手对内、外部回环都要独立验证当前路由和回送结果，认证前不会据 VPN 状态放行操控。

## 配对与诊断

长按悬浮球，在原生版设置中点「导入配对文件」，只选择本人设备的文件，大小上限为 128 KiB。按内容识别格式，取消后可再次选择同一文件。请勿向模型或他人发送配对文件。

- **DeviceHub schema 1 单设备 JSON** 支持验证后导入。记录须包含控制端身份和已完成 M6 的目标，控制端指纹和本机型号须匹配。
- **远程配对 plist 和 USB 与远程混合 plist** 可识别 XML 和二进制格式。文件缺少经验证的目标公钥和配对完成记录，无法直接导入。确认「改用系统带码配对」才会停止当前连接并由系统重新配对。Sauger 不使用文件里的控制端密钥或 USB 证书。若有设备标识或设备发现密钥，信息不符时会拒绝替换。文件没有这些信息时无法核对其所属设备，仍须独立完成本机授权。
- **普通 USB 配对 plist** 不支持远程配对。可返回设置点「本地生成配对文件」。文件损坏或格式错误时，请重新选择。

格式依据为 [idevice_pair 固定版的导出接口](https://github.com/jkcoxson/idevice_pair/blob/fc18e590b54c3a152b060cb54cf84d36627baf36/src/backend/pairing.rs) 和 [idevice 0.1.68 的远程字段](https://docs.rs/crate/idevice/0.1.68/source/src/remote_pairing/rp_pairing_file.rs)。该版本分别导出 USB 或远程记录，混合支持范围为两组字段位于同一个顶层字典。远程记录的公钥属于控制端。可选的设备发现密钥不能替代目标签名公钥，USB 证书也不能证明远程身份。识别只检查字段类型和结构，不验证所选 plist 的密钥对或证书。

通过文件选择改用带码配对时，DeviceHub 在独立的本机专用、不同步钥匙串条目中保存新生成的身份及 M5、M6 进度。认证和就绪验证通过后才替换未变化的原记录。失败或取消时清理暂存，异常退出留下的暂存不会用于连接，下一次连接或清除记录时会尝试清理。旧 JSON 候选只在内存中验证。

同机来源校验、配对身份验证、认证后的设备标识匹配与开发者服务就绪检查均保留。导入需本人确认，经路由、认证、画面和输入验证后才写入应用专用钥匙串。回环丢失、画面失效或身份不符时禁止继续输入。系统服务未准备、服务不完整和准备状态不明分开提示。请按提示在兼容 Mac 的 Xcode 中确认设备准备状态。Sauger 不会代为下载、挂载或签发开发者镜像。配对或连接失败时可复制脱敏错误，诊断不应包含配对码、身份凭据或原始画面。

## 活动与快捷指令

实时活动、通知和灵动岛依赖设备及系统授权。锁屏可能被他人看到，请先关闭敏感内容。快捷指令由 AppShortcutsProvider 声明。只有官方工具生成并收录 `Metadata.appintents` 后才可在设备验证系统发现。Ubuntu-xtool 当前不能直接运行 SDK 内的 macOS arm64 处理器。应用内仍可使用悬浮球。

## 依赖和许可

核对了 [指定源码](https://github.com/anandx/skydive-ios/tree/42217f274467e1bb375b81fd816a3a921d20c469)、根 Package.swift、Runtime 与 Voice 包、原生适配、隧道、配对、输入、示例客户端和声明。上游为 Apache-2.0，DeviceHub 固定在 1fcdfb0a6799b62f05625d0cbb359bec57256b94。授权、归属及依赖说明在 Notices/SkyPhone，第三方说明是上游完整记录，其中也包括本项目未使用的可选组件。本地个人构建使用原版 SkydiveHero.png 和 Skydive 标记轮廓，应用桌面图标保持不变。Metal 着色器由设备端 makeLibrary(source:) 编译，静态回退也使用原版中心图。代码许可不涵盖第三方美术和商标，请勿在未取得授权时分发。项目根许可保持不变。

SkyPhone/prepare.py 固定并核验源码 zip 的 SHA-256。脚本只将白名单源码解压到 .vendor/skyphone/CellUse。它通过 external_runtime.py 为隔离的 CellUseConnection 副本加入已开启回环核验、设备身份验证和受限的命令与帧入口。原生依赖使用上游校验的媒体补丁和标准配对，并在独立 Rust 副本增加本机来源限制。禁止改用示例的免 PIN 构建流程。

在具备现有 Sauger 引擎、NodeMobile、libgit2 等依赖的 Mac 上，可用 Xcode 27、XcodeGen、Rust 1.95 及对应 iOS 目标准备原生工程。以下是 Xcode 工程的准备步骤。WSL 上的 xtool 流程见后文。

1. 在仓库根目录运行 `python3 SkyPhone/prepare.py`。已有归档可传 `--archive <path>`。
2. 在隔离的 CellUse 目录运行 `python3 Scripts/bootstrap.py`，回到仓库根目录执行 `python3 SkyPhone/prepare.py --guard-pairing`。再在隔离的 CellUse 目录执行 `bash .build/guarded/Scripts/build-protocol-xcframework.sh`。使用官方 Xcode 和 Apple 目标工具链。不要使用旧的未限制同机来源的框架。
3. 回到仓库根目录运行 `python3 SkyPhone/prepare.py --generate`，单独生成 SaugerPhone.xcodeproj。主应用嵌入 LiveProcess、SkyPhoneActivity 和 SkyPhoneTunnel。原生目标的 SAUGER_ID、扩展标识和签名团队应匹配。没有可用签名或系统不允许本机带码配对时，原生能力不可用。

## 在 WSL 重现原生依赖验证

项目的 `SkyPhone/Validation/wsl.py` 用于在 Linux 上编译设备静态库、验证 Swift 导入并检查宿主。需要 Python 3.11+、git、curl、tar、Swift 6.4.4、Clang、LLVM 工具和已配置的 Darwin iPhoneOS 27.3 SDK。本机使用 Ubuntu-xtool。源码归档来自 [固定提交的 GitHub zip](https://codeload.github.com/anandx/skydive-ios/zip/42217f274467e1bb375b81fd816a3a921d20c469)，SHA-256 为 `a0e5ac899220c215a58990909769a4ea387b311c915946c5f7acc756bdbd26ca`。从仓库根目录执行下列命令，首次运行需要下载源码、局部 Rust 工具和锁定的 Cargo 依赖。工作目录须位于支持 POSIX 权限的文件系统。

```sh
python3 SkyPhone/Validation/wsl.py --archive .build/sky011/ref.zip --work "$(mktemp -d /var/tmp/sauger-check.XXXXXXXX)"
cd .build/sky011/DeviceHubFFI
sha256sum -c SHA256SUMS
```

需要复用已核验的上游源码时，可在第一条命令附加 `--hub <DeviceHub 目录>`。该参数应只指向此项验证的专用临时目录。脚本按固定哈希校验并应用媒体补丁，标准带码配对保持不变。

## xtool 接入与无签名链接探针

普通版和轻量版按当前源码自动编译并登记 `SkyPhoneActivity`，扩展使用当前宿主标识后缀 `.activity`，最低 iOS 17。两种构建均不引入本机设备库、VPN 或隧道。全量版的 Linux 链接输入只有 ARM64 的 `runner.a`。原生版需要额外参数，目标是 arm64 iOS 27.0，SDK 固定为 27.3，支持与现有 LiveProcess、MDK、WASI、Git 和 NodeMobile 配置同时选择。

### 仅生成依赖和运行探针

以下命令从仓库根目录执行，不启动 xtool 应用构建，不生成应用包，不签名。使用一个新的 WSL 临时目录，保留标准配对和现有 SDK。已有可信的固定源码缓存可复用。原生输入目录必须是新路径，不能覆盖已有目录。

```sh
work=$(mktemp -d /var/tmp/sauger-phone.XXXXXXXX)
sdk="$HOME/.swiftpm/swift-sdks/darwin.artifactbundle"
python3 -B SkyPhone/Validation/wsl.py --archive .build/sky011/ref.zip \
  --work "$work/deps" --xtool-output "$work/kit"
python3 -B xtool/build.py --check-sdk --sdk-path "$sdk" --sdk-version 27.3 \
  --skyphone-native --skyphone-kit "$work/kit"
python3 -B xtool/test_skyphone.py --probe-dir "$work/probes" \
  --sdk-path "$sdk" --sdk-version 27.3 --skyphone-kit "$work/kit"
python3 -B SkyPhone/Tests/loopback.py
(cd xtool && python3 -B -m unittest test_local_sdk test_skyphone)
```

用 26.5 SDK 检查基础版时，在最后一个探针命令中省略 `--skyphone-kit`，改传配套的 Darwin SDK 目录和 `--sdk-version 26.5`，并换用新的探针目录。仅运行最后一条单测命令不需要 SDK。校验输入集时会拒绝错误 SDK、错误平台、架构不匹配、文件缺失、摘要不符、修改过的权限声明和不兼容的工具链。离线的 kit.json 记录了生成时文件哈希，须从可信源码生成。该清单不提供发布方签名。

### 后续正式构建的选项

在已有全量版参数上追加 `-SkyPhoneNative -SkyPhoneKit <依赖目录> -SDKPath <Darwin SDK 目录> -SDKVersion 27.3`。WSL 对应参数是 `--skyphone-native --skyphone-kit <目录> --sdk-path <目录> --sdk-version 27.3`。原生版单独使用 `skyphone-native/iphoneos-27.3/` 输出子目录。对原生成品复核时使用 `-Verify -SkyPhoneNative -SDKVersion 27.3`，保留当时使用的 LiveProcess 和 Nyxian 开关。未指定原生模式时继续使用原部署目标和原输出目录。

原生输入共 64 项，含 21 个 Swift 设备模块、对应的 21 个目标对象、两项 C/C++ 包装对象、DeviceHubFFI 静态库和头文件、两项 G2P 资源、权限声明和许可文件。原生版启用 `SAUGER_CELLUSE`，链接 PhoneProbeCore、PhoneProbeRouting、CellUseRuntime、DeviceHub 和 SkyVoice。独立回环扩展直接编译 SkyPhone/Tunnel 中的提供器和共享的 SkyLoopbackProfile.swift，不链接上游自动控制器。新 kit 还需收录 diagnostics.py，并提供本机配对、就绪和诊断三个版本符号。DeviceHubKit 和 DeviceHubLive 使用 guarded 目录中的独立副本。

### 原生版签名清单

| 目标 | 默认 Bundle ID | Packet Tunnel Provider |
| --- | --- | --- |
| Sauger | `local.sauger.mobile` | 需要 |
| SkyPhoneTunnel | `local.sauger.mobile.tunnel` | 需要 |
| SkyPhoneActivity | `local.sauger.mobile.activity` | 无需 |
| LiveProcess（可选） | `local.sauger.mobile.LiveProcess` | 无需 |

相较仅外部回环的版本，新增一个扩展和一份独立描述文件。包含 LiveProcess 时合计四个应用标识。各标识与签名团队需匹配，改主标识时同步修改三个扩展前缀。主应用与回环扩展都须在描述文件与实际签名中获得 `com.apple.developer.networking.networkextension = [packet-tunnel-provider]`。构建脚本在 IPA 旁提供 Host.entitlements 和 Tunnel.entitlements 供核验，不会赋予实际权限。缺少资格或用户拒绝时不能承诺内置回环可用。

以下命令使用上文生成的 kit 和 SDK。指定未占用的输出路径可保留旧版交付。构建命令只生成未签名的本地 Release。

```sh
out=xtool/dist/phone-manual/iphoneos-27.3
python3 -Bu xtool/build.py --nyxian --live-process --skyphone-native \
  --skyphone-kit "$work/kit" --sdk-path "$sdk" --sdk-version 27.3 --output-dir "$out"
python3 -B xtool/verify.py --nyxian --live-process --skyphone-native --sdk-version 27.3 --output-dir "$out"
```

## 历史记录（下列构建不适用于当前版本）

### 设备库更新前的预检记录

以下预检使用的临时 kit 已停用。新版设备库还需收录 `SkyPhone/Validation/readiness.rs`，同时导出本机配对和开发者服务就绪检查的版本符号。构建时请用上述命令在新目录重新生成依赖。

在 Ubuntu-xtool 上使用 Swift 6.4.4 和 iPhoneOS 27.3 SDK。运行时生成代码冻结后，重新编译了 PhoneProbeRouting、CellUseRuntime 和相关 DeviceHub 目标。验证使用 `/var/tmp/skyext.MDEE4AI4/verified/kit`，清单 SHA-256 为 `5343d13ed8d6dc5277ac5116e425e7b9a8b73faeeeb28f47fb4c969ad4fd7cb4`。该目录是临时构建输入。旧版 70 项 kit 已被当前校验器拒绝。

- 独立编译了实时活动并检查了原生版 23 项扩展及资源。对每项替换摘要，验包器都拒绝了改动。原版中心图 PNG 与固定来源归档的摘要相同。
- 使用真实的设备模块、包装对象和 DeviceHubFFI，分别通过 SDK 的 ld64.lld 和 SwiftPM 清单中的链接参数构建了未签名探针。两份探针都链接 Metal、MetalKit、Speech 和 AVFAudio，包含外部回环检测、配对和 SkyVoice 入口，未链接 NetworkExtension。ld64.lld 提示对 iOS 平台支持有限，部分音频和显示接口有弃用警告。
- Swift 编译器从实际宿主源码提取了「打开手机助手」「暂停手机助手」「停止手机助手」及其提供器。生成的 `.swiftconstvalues` 仅用于编译检查，不随包冒充系统注册元数据。
- 以上预检不生成 IPA。系统快捷指令发现、操作按钮、设备端 Metal 渲染、真实语音、共享、配对、操控与通知仍需真机验证。

## 历史版本 011 的验证记录

以下为旧版构建和独立复验的原始证据。旧版的内置隧道、签名权限、依赖数量和输出目录均不适用于当前版本。

**旧版同机配对库记录，现已停用。** 当时在 Ubuntu-xtool 的 `/var/tmp/skyfix.KboHzsYK/kit` 生成并校验了 70 项输入。kit.json 的 SHA-256 为 `0fe6315f73a6b807d1aeb0b66bf170192f545d46a850457a26f2299bb1d2e54f`，设备静态库的 SHA-256 为 `6764186ddc7e1707b6834be615022d603a10b4fb501ff986778d1288280ff380`。复用经校验的 Swift 对象和包装对象，重新编译 Rust 库并更换对应头文件。旧的 `/var/tmp/xtool-sky-Fs1ZGrR0/kit-cli` 被拒绝。重新制作依赖可使用下文的 `--xtool-output` 路径。以上是临时验证输入，未生成整包。

- 本轮在 Ubuntu-xtool 的 `/var/tmp/skyfix.KboHzsYK` 复测，`displaytest2.log` 共 74 项通过。合成画面使用不同的系统 JPEG 与本地复核值，模拟服务只收到了两张系统来源图片，模型决策通过实际原生交付函数恰好派发一次点击，并观察到操作后新画面。另覆盖无授权、错误尺寸、旋转、错帧、黑屏、过期、断线、流替换、输入边界撤销、等待中撤销、仅文字自测及通知隔离。未连接设备或真实服务。
- 27.3 SDK 的 `display-host4.log` 记录宿主和隧道类型检查。`display-final.log` 记录生成清单和定向编译，原生版 17 个、常规版和 Lite 各 13 个手机助手对象通过。无签名独立探针 `display-cap4/capture.probe` 与 `display-cap17d/capture.probe` 分别针对 iOS 27 和 17，后者使用 SDK 的 compiler-rt 并弱链接 ScreenCaptureKit。当前 SDK 对 UIScreen.screens、UIScreen.main 和部分音频 API 有弃用警告。未改变配对库、校验清单或构建标志，当时使用的 70 项 kit 仍然匹配。系统实际帧状态、时延、后台切换、配对和通知显示仍须真机验收。

当前 WSL SDK 的 appintentsmetadataprocessor 和训练处理器是 macOS arm64 可执行文件，构建计划只有空的元数据阶段。xtool 现在只收录由同一次宿主构建产生的 Metadata.appintents，验证路径和摘要。缺失时显示提示，不伪造注册记录。需要能执行官方元数据处理的构建环境并实测系统注册，才能承诺快捷指令与操作按钮可用。证据为 `/var/tmp/sauger-27-precheck.yhnk0nib/appintents.log`。

### 横幅与实时工具回合复验

复验目录为 Ubuntu-xtool 的 `/var/tmp/privacy011.ySd8kSH8`。输入是工作区独立快照和 `/var/tmp/re011.EtuAoUu7` 的原验收夹具。三个原用例保持原断言。使用本地 SSE、模拟 WSS、内存钥匙串、合成图像、声音和通知中心。未读取真实密钥、连接服务或设备。

| 原验收用例 | 修复前 | 当前快照 |
| --- | --- | --- |
| testToolPrivacy | 两处外显用户原文 | 活动正文为空，横幅为“打开 Sauger 查看” |
| testConcurrentPrivacyPreference | 已有的第二个实例继续展示正文 | 两个实例同步关闭，重新开启不恢复旧正文 |
| testPostToolStatus | 设备检查进度残留 | working 为 false，状态为“已收到回复” |

`before.log` 记录 93 项中的 3 个用例、4 条断言失败。`after1.log` 记录同组 93 项全部通过。`final.log` 为 100 项全部通过，`results.txt` 按名称核对原独立复验 89 项均在内。另有工作区新增的 4 项设置测试和本轮 7 项回归。中间一次新增中断测试在本地异步回执出队前检查了数量，修正测试等待条件后，同时验证了回执恰好一次且内容为取消。

仓库中的 `Tests/SaugerTests/SkyPhonePrivacyTests.swift` 独立覆盖脱敏、全局设置版本、失效授权和状态清理。`SkyPhone/Tests/ReplyPrivacy.swift` 是原独立 Audit 夹具的 3 项集成补充，需在隔离副本将它附加到 cases.swift 后运行 build_fixture.py。当前副本已生成包含原用例及增补用例的 Tests/SaugerTests/Audit.swift，可直接复跑。

```sh
cd /var/tmp/privacy011.ySd8kSH8
export TMPDIR="$PWD/temp" HOME="$PWD/home" CFFIXED_USER_HOME="$PWD/home"
export XDG_CONFIG_HOME="$PWD/home/.config" XDG_DATA_HOME="$PWD/home/.local/share"
swift test -j 4 --filter 'SettingsPresentationTests|SkyPhone|ComposerRelayTests|ComposerRelayHistoryTests|RelayProfileTests|ProtocolAdapterTests|RelayVaultTests|^SaugerTests.Audit'
```

本轮 27.3 SDK 检查见 `/var/tmp/skyfix.KboHzsYK/privacy-host2.log` 和 `privacy-ios.log`，前者包含实际宿主和隧道类型检查，后者覆盖清单、已有活动扩展探针复核及手机助手对象定向编译。原生版 17 个、基础与 Lite 各 13 个对象通过。现有 70 项 kit 和 SDK 隔离检查通过，配对库无需更新。未验证真实 iPhone 和 iPad 的多窗口并发、锁屏及灵动岛更新延迟、系统投递与撤回、后台中断、实时服务行为或真实控制。未签名或打包。

### 独立验收复测

证据目录为 Ubuntu-xtool 的 `/var/tmp/skyfix.KboHzsYK`。复制独立验收夹具后，将原先断言错误行为的测试改成断言正确行为。修复前 `before.log` 中 54 项有 31 个失败断言，修复后 `after2.log` 同组 54 项通过。再纳入新场景的 `after5.log` 共 69 项通过，含 012 的内存钥匙串测试。仅使用模拟音频、合成画面、测试密钥和本地事件接收器。将真实宿主方法、原生交付方法、Relay 和上游输入投递函数接入夹具。系统网络、权限、硬件、通知中心和设备均为替身。

| 独立验收问题 | 复测结果 |
| --- | --- |
| 1. 原观察和复采样本 | 分开保留模型观察标识和复采标识。相同像素与尺寸的新样本恰好交付一次，过龄、代次变化、旧帧、内容变化、焦点不符和重复输入被拒绝。回主屏、微信启动、点击、中文输入均通过原生交付边界。 |
| 2. 文字自测 | 实时自测使用独立文字输入、无会话上下文、无工具和仅文字输出。伪造控制调用不增加 HTTPS 请求、画面、回执或历史。 |
| 3. 同机配对 | `rust.log`、`peer.log` 验证同机门禁目标编译和合成地址拒绝分支。配对驱动核对显式开启、锁定拒绝、模拟 PIN、输入就绪、断开、多配对和隧道失败。没有连接真实设备。 |
| 4. 打断 | 验证新语音先提交、旧生成后结束的顺序，未发送的旧请求被移出队列，晚到音频、工具和重复回执被拒绝。正在执行的工具取消后返回一次取消回执。 |
| 5. 反馈与统计 | HTTP 429 与网络中断分开。静态等待可继续，等待、受理、画面变化、结果不确定、丢弃、取消分别累计。仍有有效授权的可恢复控制失败返回一次失败回执，断线或失去授权则立即停发。画面变化不证明目标成功。 |

另外验证暂停前未完成取帧、上传后迟到回复、共享选择取消、切换、撤权和旧帧回调，以及后台横幅开关、权限拒绝、预览隐藏、分片去重、旧链接拒绝与点击无操作。iPhone、iPad 的覆盖限于通用界面代码、UIDeviceFamily 声明和通知政策，未运行设备 UI。

27.3 SDK 下 `recheck.log` 记录原生 17 个、常规版和 Lite 各 13 个手机助手目标对象编译成功。原生依赖的直接和 SwiftPM 参数链接分别见 `ios2.log`，输出为 21508016 和 21508056 字节。系统采集独立探针见 `cap3` 与 `cap17c`，iOS 17 目标使用 SDK 的 compiler-rt 后确认 ScreenCaptureKit 是弱链接。通知版活动扩展见 `widget1`，`host5.log` 记录含 SaugerApp 的宿主和隧道类型检查。8 项 xtool SDK、权限和元数据收录边界检查通过。没有运行整包构建、签名、推送或真实模型请求。设备兼容性、系统弹窗、真实点击与跨应用行为、通知和灵动岛实际呈现仍待真机验收。

### 历史版本的签名与依赖

原生输入含 22 个设备 Swift 模块及其真实目标文件、C 和 C++ 包装对象、DeviceHubFFI 静态库及头文件、两项 G2P 资源、上游许可和隧道模板。宿主的 `SAUGER_CELLUSE` 仅在该配置开启。SwiftPM 使用独立输入目录的模块搜索路径和显式链接对象。隧道使用 `.tunnel` 后缀和 `SkyPhoneTunnel.PacketTunnelProvider`。用户需批准本地网络、VPN 和配对。主应用与隧道都需获得 `com.apple.developer.networking.networkextension = [packet-tunnel-provider]`。构建流程为后续签名保留 Host.entitlements 和 Tunnel.entitlements 两份声明，声明本身不授予权限。没有适配的描述文件、签名或系统授权时无法运行设备控制。

- 已下载并检查 DeviceHub 1fcdfb0、idevice a64b886、SwiftSyntax 603.0.2 和 DeviceHub 锁文件选定的宏与基础依赖、FluidAudio v0.18.8（7e73ea3）。本机未下载任何语音模型或整套 Xcode。Swift 6.2+ 的 FluidAudio 清单仅启用 TTS，避免启用 NeMo 预编译库。
- 使用 [Rust 1.95.0 发布清单](https://static.rust-lang.org/dist/channel-rust-1.95.0.toml) 校验 rustc、Cargo、Linux 和 aarch64-apple-ios 标准库，在工作目录内安装。为 Linux 构建脚本指定现有 Clang 为链接器，目标使用 iPhoneOS 27.3 SDK、Clang、llvm-ar 及部署下限 27.0。核心命令是 `cargo build -j 4 --manifest-path Rust/Cargo.toml --package device-hub-ffi --release --locked --target aarch64-apple-ios`。
- 旧验证阶段的产物为 `.build/sky011/DeviceHubFFI/arm64-apple-ios/libdevice_hub_ffi.a`，49,471,576 字节。此版本已停用，其 SHA-256 为 `ca1ca517cbd0014718d950d15572a2b2f4b8f65222a4cf4ec93aad9fa4b65095`。首次 /tmp 产物在 WSL 临时目录重建时丢失，改用 /var/tmp 重建后复制到项目忽略缓存，两个构建的哈希不同。复核应以实际产物旁的 SHA256SUMS 为准。
- 同目录 macho.log 显示 arm64 Mach-O 对象、iOS 最低 27.0。Swift 导入真实 module.modulemap 和头文件后生成 Import.o，imports.log 的 `_dh_ffi_abi_version` 对应 exports.log 的同名导出。LLVM 21 不能解析 Rust LLVM 22 的全部嵌入位码，使用 `llvm-nm --no-llvm-bc` 检查原生对象的符号表。没有声称完成链接或调用该函数。
- Swift 验证产生 22 个真实模块，包含完整 FluidAudio TTS 源码、SkyVoice、DeviceHubLive、CellUseRuntime 和宏依赖。SwiftModules.tar.gz 缓存在同目录，包含本工具链生成的模块和宿主宏插件，仅用作验证记录。编译模块不代表生成了可再分发的框架，也不等于校验了全部资源和 C++ 链接。
- 上游正式脚本 `Scripts/build-protocol-xcframework.sh` 检查 macOS、xcrun 和 Xcode 27，要求设备及模拟器两套库并调用 xcodebuild。这里验证了 Linux 可产生单个设备静态库和 Swift 模块。正式 XcodeGen 工程仍需适配的 DeviceHubFFI.xcframework、项目原有编译资源和 Xcode。未更改系统限制，未对应用或扩展签名。

### 先前构建记录（旧 kit 已停用）

- WSL 使用带版本的 Darwin SDK 自带 ld64.lld。系统默认的 ld64.lld 无法识别 27.3 的部分 TAPI 目标。匹配的链接器成功输出 arm64 iOS 可执行探针，仍打印 iOS 平台支持有限的警告。所有探针指定 `-no_adhoc_codesign`，检查 LC_BUILD_VERSION 和 LC_CODE_SIGNATURE。没有运行这些设备二进制。
- 在 26.5 和 27.3 SDK 下独立编译并链接实时活动扩展，最低 iOS 17，分别为 131144 与 131336 字节。在 27.3 SDK 下隧道扩展独立链接为 224680 字节，最低 iOS 27。核验扩展入口、版本、系统框架依赖和 rpath。单独读取两套扩展和资源元数据，基础 2 项和原生 23 项均通过，逐一破坏摘要时全部拒绝。
- 合并全部 22 个 Swift 设备对象、两项 C/C++ 对象和实际 Rust 库完成独立链接。该探针有单独的入口，引用 DeviceHubFFI、CellUseRuntime、DeviceHubLive 和 SkyVoice。没有用桩、忽略未定义符号或替换库。早期直接用 Linux Clang 时它省略了目标平台参数，现已在原生配置中显式选择支持 `-platform_version` 的 Darwin 链接模式。
- 在独立目录中用已核验的固定源码和本机 Cargo 缓存离线重跑 `--xtool-output`，得到 70 项输入及 kit.json。用这套输入直接链接得到 21506704 字节的设备探针，SHA-256 为 `3da32325fbba3018301a137860b8ec09f7e256392d534ec4e9f8ebbe5554c8ca`。从最新 SwiftPM 清单读取实际链接参数交给 swiftc 后，生成 21506744 字节的设备探针，SHA-256 为 `697bbcc7df1487af53cda1ad834615cd687b67919296da7eaf18f32106a03c4f`。本次工作目录为 Ubuntu-xtool 的 `/var/tmp/xtool-sky-Fs1ZGrR0`，其中 kit-cli 是旧版原生输入目录，不再用于打包，logs/cli.log、logs/primary26.log、logs/primary27.log、validated/native/manifest.json 和 validated/driver-link.log 保留了复查记录。这些均为临时证据，后续可按上节命令重建。
- SwiftPM dump-package 核对了普通版、轻量版与同时启用 LiveProcess、MDK 的原生清单。按当前单 ARM64 配置，分别用两套 SDK 对 xtool 收集后的基础版宿主编出 9 个手机助手目标文件，原生版编出 13 个。7 项 SDK 和配置回归通过。PowerShell 与 Python 的 SDK 检查命令均已实际运行。
- 本轮没有运行 `xtool dev build`、整包组装、IPA、签名、安装或设备连接。完整宿主最终链接、扩展随宿主签名和安装、灵动岛刷新、开发者服务、配对授权、隧道网络以及语音模型播放仍待独立验收。

### 历史版本的前期验证

- Linux SwiftPM 使用 `swift test --filter 'SkyPhoneTests|SkyPhoneRealtimeTests|ComposerRelayTests|ComposerRelayHistoryTests|RelayProfileTests|ProtocolAdapterTests'`。隔离快照的六组测试共 33 项通过，其中手机助手 17 项。本地 URLProtocol 模拟服务通过真实 Relay 检查同域不同路径、模型、鉴权和 SSE。实时语音使用本机事件收发器、合成 PCM、测试图片和虚拟密钥，覆盖格式协商、模型替换拒绝、切站后停止发送、断线重连、打断、工具回执、历史删除和文字授权失效。没有发送真实模型请求、读取用户凭据或连接设备。
- `bash SkyPhone/Tests/gestures.sh <已核验的上游目录>` 使用实际 PhoneInputDelivery 和本机事件接收器，点击、长按、滑动、滚动、拖动、输入和中断后释放均通过。该测试不会生成设备连接。
- 指定上游的根包和 Runtime 分别运行 Linux 测试，CellUse 与隧道 44 项通过，PhoneProbeCore 54 项通过。Linux Runtime 包不含 Apple DeviceHub 适配。
- WSL Swift 6.4.4 以 arm64-apple-ios17.0 分别使用 iPhoneOS 26.5 和 27.3 SDK，带完整版本标志的应用改动主文件和 WidgetKit 扩展类型检查通过。在 27.3 SDK 以 arm64-apple-ios27.0 启用 SAUGER_CELLUSE，使用以上真实模块对 011 原生宿主、SkyVoice 播放与隧道扩展完成类型检查。iOS 27 提示部分 AVFAudio 接口和 canOpenURL 已弃用但仍可编译。当前工作区 .build/sky011 下的 latest-test.log、cell.log、runtime.log、latest-check*.log、latest-widget*.log、validation.log、DeviceHubFFI/native-host.log 和 DeviceHubFFI/native-tunnel.log 是验证记录，成功且无诊断的类型检查日志为空。
- 上轮以 27.3 SDK 对当时快照的全部 App 与 SaugerCore Swift 文件分别做 iOS 17 和原生 iOS 27 类型检查，后者包含 SkyPhone/Native。使用实际 DeviceShell.h 桥接头，检查结果均为退出码 0。当前单 ARM64 配置的验证见上节。早先漏加桥接头时 NativeNode.swift 找不到 sg_node_host，补齐工程配置后通过。结果在 full-check27.log 和 full-checknative.log。之后的单实例保护调整另做 011 主文件检查。以上步骤是 Swift 前端验证，未执行 SwiftPM 为 Xcode 解析、整套 C/C++ 和资源构建或应用链接。
- 待验范围包括真实中转站对实时协议、VAD、同模型工具和图像的支持，系统权限、真实麦克风采集、打断与回声、语音模型播放、配对与 VPN、本机开发者服务、后台执行、快捷指令、灵动岛、粘贴确认和跨应用操作。未打 IPA、签名、提交或推送。
