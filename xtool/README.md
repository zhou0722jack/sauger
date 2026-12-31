# 在 WSL2 本地打包 Sauger

非 Lite 包自动编入 iSH 和 Alpine x86 初始系统。首次构建还需要 Python 3.11+、patch、Clang、LLD、llvm-ar 和 Ubuntu 的 GPL 文本。固定上游来源、许可、受限执行、单测命令及 Node/npm 的兼容边界见 [本机 Alpine 终端](../docs/linux-terminal.md)。

如需在应用内编译 iOS arm64 项目，请先阅读 [原生构建、SDK 要求和组件许可](../docs/native-build.md)。加 `-Nyxian` 生成含 MDK 的包到 `xtool/dist/mdk/`，复核时也加该参数。下文为默认构建。

要用指定版本并保留默认输出，见 [iPhoneOS 26.5 隔离构建](../docs/native-build.md#iphoneos-265-隔离构建)。`-SDKPath` 和 `-SDKVersion` 必须成对指定，`-CheckSDK` 只验证选择结果。指定版本的 `-Verify` 只接受版本号，无需再次提供 SDK。

从仓库根目录运行 PowerShell。默认使用当前工作区，包含未提交的改动和 Git 未忽略的新增源码。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\xtool\build.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\xtool\build.ps1 -Verify
```

加 `-Head` 可改用运行时的 HEAD 作为应用源码，适合在有人同时改动工作区时验证稳定版本。两种模式使用同一套本地适配脚本，成功后替换同一份输出。可用 `-Distro Ubuntu-xtool` 指定 WSL 发行版。也可以在该发行版的仓库根目录直接运行以下命令。

```bash
python3 -B xtool/build.py          # 当前工作区
python3 -B xtool/build.py --head   # 仅取已提交的应用源码
python3 -B xtool/verify.py         # 单独复核已生成的包
```

## 成品与快照

| 文件 | 内容 |
| --- | --- |
| `dist/Sauger-unsigned.ipa` | Release、iPhoneOS arm64、iOS 17.0 起，适用于 iPhone 和 iPad |
| `dist/Sauger-unsigned.ipa.sha256` | 最终压缩包的 SHA-256 |
| `dist/build.json` | UTC 时间、应用版本、构建号、工具版本、SDK、基准提交、输入文件哈希、快照摘要、相对 HEAD 的变化和资源校验数据 |

以上路径均相对 `xtool/`，已在本目录忽略。构建出错时先检查退出码和快照时间，之前的成功产物可能仍在。IPA 未签名，不含描述文件，未做真机安装或运行验证。脚本不登录 Apple、不调用云构建、不推送、不上传。

`build.json` 的 `files` 保存复制时的原始字节哈希，`snapshot` 是按路径排序后的哈希表摘要，`changed` 比较时忽略文本换行差异。打包启动后其他人继续修改的文件不会进入已经复制的快照。若要检查侧栏是否纳入，可查看 `files` 中的 `App/WorkspaceLayout.swift`、`App/WorkspaceCreationSheets.swift` 和 `Sources/SaugerCore/SidebarWorkspaceModel.swift`。快照摘要用于辨认源码，不保证不同时间生成的 ZIP 逐字节相同。

## 本机环境

- 已验证 WSL2 Ubuntu-xtool（Linux x86_64）、xtool 1.26.0、Swift 6.4.4 及 Swift SDK 的 iPhoneOS 27.3。运行 `swift sdk list` 应能看到 `darwin`。构建从 Swift SDK 的 `swift-sdk.json` 读取 `arm64-apple-ios` 对应的 SDK，使用 Swift 工具链的 Clang、ld64.lld 和 llvm-ar。
- 需要 Python 3.10+、Bash、Git、curl、tar 和 unzip。Windows 的关联工作树需要 WSL 可以调用 `git.exe` 读取 Windows 格式的 gitdir。无需在系统安装 Go、Node、npm 或 zip。
- WSL 的 `~/.cache/sauger-local-xtool/` 存放下载文件、独立 Go 工具链、模块和编译缓存。每轮使用新的 Linux 临时目录，退出时清理。首次构建需下载缺失的依赖。Go 1.27.5 的 Linux amd64 包从官方 `dl.google.com/go/` 下载，固定哈希取自 [Go 官方清单](https://go.dev/dl/?mode=json)。NodeMobile、许可证和 libgit2 按仓库 CI 固定的 SHA-256 检查。可只读复用根目录 `.vendor` 的指定 npm 压缩包，仍由 CI 资源脚本校验哈希。Go 依赖按 go.sum 下载并执行 `go mod verify`。

## 适配方式与验证范围

打包时，`node_mobile.py` 仅对已固定哈希的 NodeMobile v18.20.4 真机库清除 STABS 调试记录并更新符号索引，保留全部导出符号。处理前后均校验 SHA-256。结果与 [GitHub Xcode Release 构建](https://github.com/zhou0722jack/sauger/actions/runs/51933895291) 中的动态库逐字节相同，共 49,246,656 字节。此步骤完全在本地执行，不下载 GitHub 构建产物。升级 NodeMobile 时需重新核对 Mach-O 布局和输入、输出哈希，未知版本会停止打包。

1. 从 App、Sources、Engine、指定的 ci 资源脚本、Info.plist 和 Sauger.xcconfig 选取输入。排除已有的 Engine/assets、构建输出及其他无关文件。仅在暂存区统一文本换行、生成 Package.swift 和 xtool.yml。把 App 与 SaugerCore 合为 Swift 目标，按需补上 `import DeviceShell`。将 NativeNode.c 放入 DeviceShell，启用原生 Git 和 WASI。
2. `prepare.sh` 运行项目自带的语言与前端资源准备脚本。先用 wasip1/wasm 构建 go.wasm，再以 `GOOS=ios GOARCH=arm64 CGO_ENABLED=1`、`-tags sauger -buildmode=c-archive` 生成 iPhoneOS 静态引擎。Clang 目标为 `arm64-apple-ios17.0`，Go 链接器显式使用 `-extar=llvm-ar` 生成 Apple 归档索引。
3. 运行 `xtool dev build -c release --triple arm64-apple-ios17.0`，链接时使用 -S 排除调试记录，映射 Swift 源码路径，并在未签名主程序副本中去掉 Linux 工具链的绝对 RPATH。只打包动态 NodeMobile 的二进制和 plist。libgit2 静态链接，并补齐双方及语言组件的 Notices。使用项目配置补全版本、中文、后台任务标识、公开客户端 ID、场景、方向及文件共享等 plist 字段。
4. Python zipfile 写入 Payload 并保留可执行权限。验证 ZIP CRC、包结构、两份 Mach-O 的架构、平台、最低系统版本、动态依赖、签名缺失、原生 Git 和运行时符号、plist、Notices 及 SHA-256。对主程序内嵌的 7 份基础资源和 5 份前端模块逐份定位并校验内容哈希。按项目 iOS 策略，Swift、Objective-C 和 Rust 的大型按需组件只准备和抽查，不内嵌。此流程不运行 macOS 测试、模拟器或真机测试。
