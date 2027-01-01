# iOS 原生构建与 IPA 导出

开启本地命令后，主代理可调用独立的 `native_build` 工具。可以直接说「调用 native_build，先探测能力，再将 Examples/NativeBuild/HelloC 打包为未签名 IPA，报告实际调用、诊断和文件路径」。工具返回文本，原有终端的 `run`、`swift`、`objc` 继续走 WASI。

编译功能需要下文的 **带 MDK 的本地构建**。已有的未签名 `.app` 可独立打包，不需要编译器和 SDK。默认导出未签名包。明确授权开发签名后可签名导出。工具不会启动、安装、上传产物或请求远程构建。会话原有的模型服务仍会接收工具的文本输出，诊断可能包含源码片段。

## 聊天控制单设备预览

使用 `app_runtime` 查看当前项目的能力和入口。下面每行是一次调用，请替换示例中的入口、会话和控件标识。工具在[会话授权范围](turn-authorization.md)内直接操作，签名需先完成项目配置。当前前台项目与工作区必须匹配。隔离 Bot、只读工具、其他工作树或已经替换的目录不能接管会话。

~~~jsonl
{"action":"capabilities","path":"."}
{"action":"panel_open"}
{"action":"device_list"}
{"action":"device_set","device":"iphone","orientation":"portrait","zoom":85}
{"action":"preview_upsert","name":"计数器","entry_id":"入口 ID"}
{"action":"entry_select","entry_id":"入口 ID"}
{"action":"preview_run"}
{"action":"preview_inspect","run_id":"预览 ID"}
{"action":"preview_tap","run_id":"预览 ID","target":"按钮 ID"}
{"action":"preview_input","run_id":"预览 ID","target":"字段 ID","text":"测试内容"}
{"action":"preview_swipe","run_id":"预览 ID","direction":"up"}
{"action":"preview_wait","run_id":"预览 ID","text":"计数","timeout_ms":1500}
{"action":"preview_screenshot","run_id":"预览 ID"}
{"action":"device_set","device":"ipad","orientation":"landscape"}
{"action":"panel_status"}
{"action":"preview_rerun","run_id":"预览 ID"}
{"action":"preview_stop","run_id":"新预览 ID"}
{"action":"panel_close"}
~~~

`preview_validate` 只校验兼容性。交互预览运行支持的项目子集，`preview_inspect` 返回模型文本、可用按钮 ID 和可编辑的非密码字段 ID。点击通过动作 ID 调用，滑动限预览内可上下滚动的视图，等待匹配模型文本，最长 5 秒。截图仅把预览内容保存为项目内新 PNG。不要输入机密。模型检查无法证明屏幕上每一项均可见。LiveProcess 只接受用户真实触控，不支持这些自动化操作。

`native_run` 只接受当前项目源码。先检查 `capabilities`，再请求阶段 `auto` 或 `live_process`。检查 `ok`、`stage`、`launched`、`launched_native_binary`、`scene_activated` 和正数 `guest_pid`。`run_status` 和 `run_logs` 使用同一项目的 `run_id`。日志经过脱敏，`offset`、`limit` 按 UTF-8 字节计，按 `next_offset` 读取至 `has_more` 为假。启动前即开始采集扩展日志，记录加载失败和进程退出码。宿主请求嵌入原生场景后，不会因窗口状态或触控命中情况终止进程。`run_stop` 停止指定会话。重跑源码时重新请求 `native_run`。未启用 LiveProcess 时 `auto` 只能链接或签名打包，显式 `live_process` 返回错误。

`signing_config` 请求打开项目签名设置。`signing_check` 预检，`native_compile` 编译，`export_unsigned_ipa` 或 `export_signed_ipa` 导出，`verify_signed_ipa` 按产物相对路径独立验签。用导出记录的 `run_id` 请求 `save_request`、`share_request` 或 `install_request`。安装需要已验签的签名包，默认请求[远程 HTTPS 清单](local-install.md)。

要展示测试包，使用 `ipa_test_upsert`，提供名称 `name`、本次导出的 `run_id`、`bundle_id` 和 `sha256`（完整的 `artifact_sha256`）。同名更新保留列表位置。已有副本用本轮 `ipa_list` 的 `ipa_id` 替代 `run_id`。

安装清单独立于测试与预览。使用 `ipa_install_list` 查询，`ipa_install_upsert(name, run_id, bundle_id, sha256)` 登记或同名更新指定的已验签 `export_signed_ipa` 产物，`ipa_install_remove(name)` 移除。核对 `version`、`build`、完整摘要和 `valid`。失效时需重新签名导出并更新。登记不会触发 `install_request`。

`import_request` 请求系统选择器，`ipa_manage` 打开[项目副本](ipa-containers.md)。导入只保存副本。用本轮 `ipa_list` 列出的 `ipa_id` 请求 `ipa_run_request`，核对返回的运行阶段和 `run_id`。`requested` 只表示请求面板，不能据此判断已导入、保存、分享、安装或启动。原生容器运行不会安装到桌面。

## 调用 native_build

下面每行是一次工具调用的 JSON 参数。省略 `path` 默认选择当前项目根目录。路径相对于项目根目录，不能传命令、编译选项或自定义输出路径。

```jsonl
{"action":"probe"}
{"action":"plan","path":"Examples/NativeBuild/HelloSwiftUI"}
{"action":"typecheck","path":"Examples/NativeBuild/HelloSwiftUI"}
{"action":"compile","path":"Examples/NativeBuild/HelloC/main.c"}
{"action":"link","path":"Examples/NativeBuild/HelloC"}
{"action":"package","path":"Examples/NativeBuild/HelloC"}
{"action":"link","path":"Examples/NativeBuild/Clang/main.m","sdk":"iphoneos"}
{"action":"link","path":"Examples/NativeBuild/Clang/main.cpp","sdk":"iphoneos"}
{"action":"link","path":"Examples/NativeBuild/Clang/main.mm","sdk":"iphoneos"}
{"action":"package","path":"Examples/NativeBuild/HelloSwiftUI","sdk":"iphoneos"}
{"action":"package","path":"Products/Demo.app"}
```

| 动作 | 实际行为 |
| --- | --- |
| `probe` | 检查桥接、类方法、CCJob 类型、头文件、运行库和本地 SDK。探测成功时仍需查看 Swift 兼容性提示。 |
| `plan` | 扫描输入并显示计划，不调用编译器，也不生成文件。 |
| `typecheck` | Swift 使用前端的 `-typecheck`。CoreCompiler 的 Clang 接口固定执行对象生成，检查成功后丢弃临时对象。 |
| `compile` | Swift 全模块生成 `Swift.o`，每个 Clang 翻译单元分别生成 `Clang0.o` 等文件。 |
| `link` | 从源码重新编译，交给 Mach-O LLD，生成名为 `App` 的 iOS arm64 可执行文件。 |
| `package` | 从源码编译、链接、组装应用并写入 IPA。输入为已有 `.app` 时直接检查包内容并导出。 |

在「文件」App 中进入 Sauger 的「项目」目录：
- **新容器布局项目**（`Documents/项目/<项目名>/{git, main, Builds, IPA}`）：`compile` / `link` 产物输出到 `<项目名>/Builds/NativeBuild-<UUID>/`（返回 `artifact=Builds/NativeBuild-<UUID>/...`），`package` 导出的 `.ipa` 输出到 `<项目名>/IPA/NativeBuild-<UUID>/`（返回 `artifact=IPA/NativeBuild-<UUID>/...`）。源码工作区保持在 `<项目名>/main/`，不会把 `git/`、`Builds/`、`IPA/` 当作源码扫描。
- **旧布局或普通目录项目**：保持输出在项目根目录下 `NativeBuild-<UUID>/`（返回 `artifact=NativeBuild-<UUID>/...`）。旧项目迁移后仍保留对 `main/NativeBuild-*` 历史产物的读取与复核支持。

每次成功调用都会新建独立目录。失败或取消不会发布不完整产物。布局与可选安全迁移说明见 [项目目录布局与安全迁移](project-layout.md)。

### SDK 与输入

- 纯 Clang 默认 `sdk=none`，可用包内 Clang 内建头和 arm64 compiler-rt。无系统 SDK 的 C 示例只展示对象、链接和归档能力。需要 libc、libc++、Foundation、UIKit 等接口时明确指定 `"sdk":"iphoneos"`。Clang 示例目录有三个独立的 main，须分别指定文件。
- Swift 自动选择 `iphoneos`。在许可允许的前提下自行提供可信的匹配 SDK，固定放在 Sauger 文稿根目录 `Documents/iPhoneOS.sdk`，与「项目」同级。要有 `SDKSettings.json`、`usr/lib/libSystem.tbd`、标准库接口和所需框架，SwiftUI 还需 SwiftUI.framework。SDK 内的符号链接须留在 SDK 内。可在设置中手动下载或导入，IPA 和 Git 均不包含 Apple SDK。
- 带 MDK 版本的 Swift 前端为 **6.3.3**。用相同版本的 Linux 前端实际尝试过 iPhoneOS 27.3，Swift 6.4.4 的标准库接口在 `Swift.swiftinterface` 对应文件第 3076 行触发 `cannot suppress '~Copyable'`，随后报告 SDK 不受支持。工具会明确拒绝这组组合。需要与 Swift 6.3 匹配的接口，其他版本也须实际测试。宿主 Swift 6.4.4 可以用该 SDK 交叉编译下方示例。
- 已用原始 Xcode 26.5（17F42）中的 iPhoneOS 26.5（23F73）复测，Swift 与 SwiftUI 接口均为 6.3.2。本机 Linux Swift 6.3.3 对 `Examples/NativeBuild/HelloSwiftUI` 完成类型检查、交叉编译和链接。未签名示例 IPA 已回读核验。未在 iPad 测试。
- 目录输入会收集 Swift、C、C++、Objective-C、Objective-C++ 及相关头文件，跳过隐藏文件、Resources、Config、Frameworks 和构建目录。单文件输入只编译该文件，并允许同目录树内的头文件。最多 8 个源文件，单个 UTF-8 文件不超过 1 MiB，快照上限 1000 个文件、8 MiB。混合项目按语言分组，未实现 Xcode 工程解析、依赖解析、自动生成桥接头、宏插件或资源编译工具。
- 编译器仅接收内部生成的参数和临时快照，VFS overlay 使用 `redirect-only`。工具沿用本地命令开关、审阅、Bot 和子代理限制。进程中同时只允许一个原生构建，忙时明确拒绝。取消和 180 秒预算在调用间及写出前检查，不能强制中断执行中的同步 LLVM 调用。编译器在应用进程内运行，内存耗尽及前端自身的崩溃可能影响应用，建议仅处理可信小项目。

### IPA 内容与限制

源码目录可放已展开变量的 `Info.plist`，示例见 [HelloSwiftUI](../Examples/NativeBuild/HelloSwiftUI/Info.plist)。默认可执行文件名为 `SaugerDemo`，包 ID 为 `local.sauger.demo`，版本为 1.0，构建号为 1，目标固定为 iOS 17.0。可执行文件名用英文字母开始，后续为字母、数字、下划线或短横线，最多 80 个字符。

资源放在 `Resources/` 下，按相对路径复制到应用根目录。已有应用从自己的根目录读取。支持 PNG、JPEG、GIF、WebP、HEIC、ICNS、CAR、strings、stringsdict、nib、TTF、OTF、WAV、MP3、MP4、PDF、SVG。源码、普通配置文件、隐藏项、证书、SDK、签名目录等不进入资源列表。请事先确保公开资源本身无隐私数据。未支持 App 扩展、Watch、App Clips、通用胖二进制或已签名输入。

已有应用要求 `CFBundleExecutable`、`CFBundleIdentifier`、`CFBundleVersion`、`CFBundleShortVersionString`、`CFBundlePackageType=APPL` 与真实的未签名 arm64 iPhoneOS Mach-O。只按实际依赖闭包收录 Frameworks 下的未签名动态框架或 dylib，核对安装名、最低版本和依赖路径。源码打包可通过 Info.plist 的 `SaugerFrameworks` 字符串数组声明要链接的预编译框架，例如 `Kit` 对应 `Frameworks/Kit.framework/Kit` 和同目录的 Info.plist。该配置字段不会进入应用的 plist。预编译库的导入声明、头文件或 Swift 模块需由项目自行解决。

归档路径为 `Payload/<名称>.app/`，使用标准 ZIP32 store，主程序和动态库为 0755，数据为 0644。写完回读目录、文件头与 CRC32，输出字节数及 SHA-256。最多 2048 项，单个打包输入最多 64 MiB，归档数据上限约 96 MiB。它不生成可安装签名，也不能据此断言应用可启动。

## 调度与日志

`NativeBuild` 运行独立工作线程。编译阶段由 Sauger 的 `NativePlan` 基于快照生成完整参数，按任务直接调用 MDKPhaseEngine 的 `engineWithSwiftFlags:`、`engineWithClangFlags:` 系列方法和 `generatePhases`，检查 MDKJob 类型、输入、输出和 VFS 参数。链接阶段使用限定参数的 MDKJob 和 MDKPhase，避开 Swift 旧驱动的二次转发。两条路径都直接调用 `CCJobExecuteJob`，由 CoreCompiler 分派到 Clang、Swift 或 `lld::macho`。不支持的阶段、SDK 和依赖会返回错误，不会悄悄改用 WASI。

工具结果区分计划、真实调用、调用用时、返回布尔值、脱敏后的实际参数、诊断和产物。外层 `exit_code` 是工具归一化结果，0 表示该动作成功，1 表示失败。编译器的返回值为布尔值。以下是本机运行 SaugerCore 对真实 SwiftUI arm64 成品打包的日志，未在 iPhone 执行。

```text
exit_code=0 elapsed_ms=46
native_build package · arm64-apple-ios17.0 · input=Demo.app
artifact=NativeBuild-9ED1DEEC-20B8-446E-A77C-C9B04620AE58/Demo.ipa bytes=75091 SHA256=09e6abf3b7ec9bd70e9aef7d4bcdfd8f310ace7fbcffea1054d7f276ec6fbd84
打包开始 · 已有 .app · 未签名
Payload · Demo.app · arm64 iPhoneOS · Info.plist · Demo 0755
NativeZip · ZIP32 store · 3 项 · 资源 1 · 动态库 0 · 目录与 CRC32 通过
打包完成 · 30 ms
```

下例只展示设备上编译时的日志格式，尖括号表示运行时值。

```text
计划 · SDK=none · clang -cc1 (C) main.c → ld64.lld Clang0.o
MDKPhaseEngine → CCJobExecuteJob → CCCompilerJobExecute · 调用 clang -cc1 (C) · <ms> ms · result=<bool>
argv -cc1 -triple arm64-apple-ios17.0.0 … -ivfsoverlay <build>/inputs.json … -o <build>/Clang0.o -x c <build>/src/main.c
MDKPhase → CCJobExecuteJob → CCLinkerJobExecute · 调用 ld64.lld · <ms> ms · result=<bool>
```

## 本地构建与校验

在仓库根目录执行，依赖与基础配置见 [xtool 说明](../xtool/README.md)。默认构建和 Xcode 工程不包含原生编译器。带 `-Nyxian` 的工作区构建单独写入 `xtool/dist/mdk/`，包含 `Sauger-unsigned.ipa`、校验文件和 build.json。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\xtool\build.ps1 -Nyxian -Distro Ubuntu-xtool
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\xtool\build.ps1 -Nyxian -Verify
wsl.exe -d Ubuntu-xtool --exec bash -lc "python3 -B xtool/test_native.py"
```

最后一条要求 WSL 可调用 Windows 的 `swift.exe`。测试用本机 Clang、Swift 前端和 xtool 的 ld64.lld 交叉编译，另由 Windows XCTest 调用相同的 SaugerCore 工具和 ZIP 导出实现，之后由 Python 解包核对文件、权限、CRC 和可执行文件字节。测试产物位于 `xtool/dist/native-tests/fixture-*/`。可通过环境变量 `SAUGER_TEST_FRONTEND` 指定本地同版本前端来复测 SDK 兼容性。宿主链接器会输出 iOS 支持警告。未用真机验证 dyld、编译器执行、设备内存峰值或 SwiftUI 启动。

## iPhoneOS 26.5 隔离构建

仅使用自己有权用于相应环境的本机文件，核对 [Apple Xcode 与 SDK 协议](https://www.apple.com/legal/sla/docs/xcode.pdf)。脚本不获取或分发 Apple SDK，不登录，也不代为接受条款。示例所用 XIP 由用户从 Apple Developer 自行下载。下文为路径示例，请按本机实际位置调整。

### 准备和选择

已准备好本机隔离目录时可跳过第一步。第一次准备时，在 Ubuntu-xtool 下选择独立的空目录，确保 `xtool sdk status` 显示该目录尚未安装 SDK。下例的环境变量仅作用于子 shell。

```bash
(
  set -e
  prefix="$HOME/.cache/sauger-iphoneos-26.5"
  mkdir -p "$prefix"/{home,cache,config}
  export HOME="$prefix/home" CFFIXED_USER_HOME="$prefix/home"
  export XDG_CONFIG_HOME="$prefix/config" XDG_CACHE_HOME="$prefix/cache"
  xtool sdk status
  test ! -e "$XDG_CONFIG_HOME/swiftpm/swift-sdks/darwin.artifactbundle"
  xtool sdk install /path/to/Xcode_26.5_Apple_silicon.xip
)
```

用 PowerShell 在仓库根目录构建完整 Sauger，宿主工具链继续使用 Swift 6.4.4。也可以把 `$bundle` 替换为该 bundle 下 `Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS26.5.sdk` 的绝对路径。完整构建需要匹配的 xtool 平台元数据、Swift 资源和链接工具，不能只指定一个独立 SDK 文件夹。

```powershell
$linuxHome = wsl.exe -d Ubuntu-xtool --exec printenv HOME
$bundle = "$linuxHome/.cache/sauger-iphoneos-26.5/config/swiftpm/swift-sdks/darwin.artifactbundle"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\xtool\build.ps1 -Nyxian -SDKPath $bundle -SDKVersion 26.5 -CheckSDK
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\xtool\build.ps1 -Nyxian -SDKPath $bundle -SDKVersion 26.5
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\xtool\build.ps1 -Nyxian -SDKVersion 26.5 -Verify
```

输出位于 `xtool/dist/mdk/iphoneos-26.5/`。选择检查会对照 SDKSettings、arm64 声明、Swift 和 SwiftUI 接口及 xtool、SwiftPM 的解析路径。完整构建还会校验 SwiftBuild 清单中的 Swift、Clang 任务标记与实际链接参数，在 build.json 中记录 `selectedSDK` 和 `swiftBuildTasks`。Linux Swift 驱动默认传入 `--sysroot`，这里也将同一目录通过 `-isysroot` 传给 Clang，让链接器从所选 SDK 得出版本。验证脚本直接读取主程序的 `LC_BUILD_VERSION`，分别核对 SDK 与最低系统版本。路径无效、版本不符或实际选择不符时停止，不会回退到全局安装。

### 用与内置编译器同版的前端复测

在 Ubuntu-xtool 仓库根目录运行。将 `frontend` 指向已准备的 Linux Swift 6.3.3 前端。示例接受独立的原始 iPhoneOS.sdk，或上述完整 bundle。使用独立 SDK 时仍需要本机 xtool 的 ld64.lld。前端不是 6.3.3 时，显式的 26.5 复测会停止。

```bash
python3 -B xtool/test_local_sdk.py
bundle="$HOME/.cache/sauger-iphoneos-26.5/config/swiftpm/swift-sdks/darwin.artifactbundle"
sdk="$bundle/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk"
frontend="/path/to/swift-6.3.3/usr/bin/swift-frontend"
python3 -B xtool/test_native.py --sdk-path "$sdk" --sdk-version 26.5 --swift-frontend "$frontend"
```

结果位于 `xtool/dist/native-tests/iphoneos-26.5/fixture-*/HelloSauger.ipa`。脚本使用项目里的 SwiftUI 源码、Info.plist 和中文资源。Linux XCTest 用实际 SDK 和应用的 NativeEnvironment 检查发现、符号链接、VFS 和驱动参数，宿主前端与 ld64.lld 生成 iPhoneOS arm64 Mach-O，Windows XCTest 调用 SaugerCore 的打包实现，Python 独立核验 ZIP、权限、plist、可执行文件和校验值。此测试不运行 iOS 动态库。

### 设备上的 SDK

在「设置 → 开发工具链 → iPhoneOS SDK」中，首次打开和旧空配置预填 `https://nyxian.app/bootstrap/iPhoneOS26.5.sdk.zip`。该地址来自 [Nyxian 0.11.4 的 NXBootstrap.m 第 325 行](https://github.com/emexlab/Nyxian/blob/0c61cfb57ee3d85d96a7102132db4268bcaa1db3/Nyxian/LindChain/IDEFoundation/NXBootstrap.m#L325)，为第三方来源，非 Apple 官方分发。仅在有权使用时手动下载。实测 33,880,102 字节、10,236 项，ZIP 使用 Store 和 Deflate。下载校验默认采用本次实测的 SHA-256 `357fa38f5985f838998e9897b48b14c4adcd0e40241e12b5ef41b50bf75e5bbb`，仅用于识别文件变化，不证明授权或真实性。SDKSettings.json 与本机 26.5 元数据相符，不能据此认定整个 SDK 与 Xcode 相同。

也可手动导入本地 ZIP、SDK 目录或改用自定义 HTTPS 地址。已有自定义地址和校验值会保留。编辑地址或恢复默认会清除旧校验值。手填 SHA-256 用于下载和导入 ZIP，默认下载的预设值不用于其他来源或本地文件。安装前校验 ZIP 路径、CRC、版本、arm64 及 Swift 和 SwiftUI 接口，支持取消、失败回滚及移除。

如有相应授权，也可在设备上把原始 SDK 目录置于 Sauger 的“文稿”根目录，命名为 `iPhoneOS.sdk`，与“项目”同级。应能直接访问 `Documents/iPhoneOS.sdk/SDKSettings.json`，请勿再嵌套一层。保留 SDK 内部链接或等效文件。使用上文 `Xcode.app/Contents/Developer/...` 下的原始目录，xtool 的 `Developer/...` 工作副本额外加入了指向 SDK 外部的 XCTest 等链接，应用会拒绝这些链接。

主代理先调用 `native_build {"action":"probe"}`，检查结果中有 `Documents/iPhoneOS.sdk=26.5` 和 `Swift version 6.3.2`。再调用 `native_build {"action":"package","path":"Examples/NativeBuild/HelloSwiftUI","sdk":"iphoneos"}`。宿主构建选择的 SDK 不会随 Sauger IPA 安装到设备。

### 来源和许可

- 只使用 [Nyxian 0.11.4](https://github.com/emexlab/Nyxian/releases/tag/0.11.4) 中的 CoreCompiler 和 MobileDevelopmentKit 二进制、对应 plist 和 13 个 SwiftSyntax 编译器支持库。SHA-256 锁定发布 IPA、同版源码包和依赖。两个框架实现文件使用 MIT，随包保留 emexlab 和 Kyle-Ye 声明。仅导入带许可的必要接口。**CoreCompiler 使用的 CFRuntime.h 源码按 APSL 2.0 提供，见包内 Notices/Nyxian/CFRuntime.txt、APSL.txt 和 [对应源码](https://github.com/emexlab/Nyxian/blob/0c61cfb57ee3d85d96a7102132db4268bcaa1db3/Frameworks/CoreCompiler/CFRuntime.h)。**
- 不使用 Nyxian 应用主体、项目类、IDE 调度器、系统服务或其他框架。原私用包中的 NXPhaseEngine 受 EPSL 限制，旧包不能公开发布。新版不提取、编译或链接该组件，不依赖旧构建目录。MDK 和 CoreCompiler 引用 CoreFoundation 的 _CFRuntimeBridgeClasses、_CFRuntimeCreateInstance 和 _CFRuntimeRegisterClass。26.5 SDK 导出这些符号，无法保证未来系统兼容性或 App Store 审核结果。
- [LLVM-On-iOS 对应提交](https://github.com/emexlab/LLVM-On-iOS/tree/c2becf9cd633094221cbc37c487117344c8c8aae) 使用 Swift 6.3.3。LLVM、Clang、LLD、Swift、SwiftSyntax、cmark 及构建脚本的声明见 Notices/Nyxian。编译资源限 Clang 内建头、Swift shims、模块映射和 API notes。未打包平台布局、宿主插件或预编译的 Apple compiler-rt。arm64 运行库由 [LLVM compiler-rt 21.1.8](https://github.com/llvm/llvm-project/releases/tag/llvmorg-21.1.8) 源码在本地编译，面向小型项目，未覆盖所有扩展指令和运行时函数。
- 20 个 Bot 头像及适配内容来自 [Orca](https://github.com/stablyai/orca/tree/235ed560e75b2806086421047dcf685b413a5a39)，MIT 声明位于 Notices/orca/LICENSE.txt。语言运行时和 Git 声明分别位于 Notices/languages 和 Notices/libgit2。
