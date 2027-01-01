# Sauger

**在 iPhone 和 iPad 上，和 AI 一起读代码、改项目、跑测试。**

Sauger 把聊天、文件编辑、Git 和终端放在同一个工作区里。你可以让模型先读一遍项目，自己挑出要改的几行，再看着差异逐条验收。在 iPad 上，还可以把聊天和终端并排打开，直接用命令检查模型刚才改过的文件。

[快速上手](#快速上手) · [聊天命令](#聊天命令) · [构建与安装](#构建与安装) · [文档](#文档) · [鸣谢](#鸣谢)

## 快速上手

1. **连接模型。** 在设置中填写中转站的 HTTPS 接口地址、API Key 和模型。保存多个中转站后，点输入框下方的模型名称即可切换。能否使用图片、工具调用或实时语音取决于所选服务和模型。
2. **打开项目。** 可以从 GitHub 克隆仓库，也可以把 [SaugerLab](Examples/SaugerLab) 复制到「文件」里的 Sauger 文稿目录下的「项目」文件夹，再从 Sauger 打开。
3. **试一次有明确结果的修改。** 在「运行与测试」里打开 `React/index.html`，先点按钮，确认页面显示 `42`。然后在聊天里发送下面这段话。

> 找到 React 示例里点击按钮显示 42 的位置。把初始值从 41 改成 42，让第一次点击显示 43。保留按钮文字和布局。只改 React 示例，告诉我改了哪个文件、怎么验证。

重新打开预览，点按钮检查结果，再查看本轮文件差异。想让模型继续调整时，可以直接在变更行上写批注，选定模型后一起发送。

## 在同一个工作树里协作

- **多标签和分屏**　从顶部标签切换聊天，点「＋」新建聊天或左右分屏。两栏分别保留草稿和消息队列，拖动中间的分隔线即可调整宽度。
- **排队和插话**　模型忙时，可以把下一条消息放入队列，或把补充要求作为插话发给当前任务。排队消息支持编辑、排序和合并。中断后，先核对结果不明的写入，再继续执行。
- **历史和回退**　搜索已保存的消息，把某段回复引用到输入框。回退默认只影响对话。存在可用快照时，可以查看受影响的文件，再决定是否一并恢复。
- **Bot 和子代理**　Bot 可以使用独立工作区，或绑定一个项目。把目标、验收条件和交付文件放进待办，跟踪执行者、决策和测试结果。提醒与巡查在应用回到前台后补查，iOS 挂起期间不能保证持续运行。

## 聊天命令

在普通项目聊天的输入框开头键入 `/`，可以查看当前会话可用的命令和技能。

| 命令 | 用途 |
| --- | --- |
| `/plan` | 先只读调研并制定计划，确认开始后再改项目 |
| `/goal` | 设定目标，跟踪执行和复核进度，支持暂停与恢复 |
| `/btw` | 在旁边开一个只读对话追问，主任务继续运行 |
| `/fork` | 从已完成的回复创建分支，保留原会话 |
| `/compact` | 压缩模型上下文，查看压缩前后的用量 |
| `/clear` | 清空后续请求的模型上下文，保留可见记录 |
| `/new` | 开始新聊天 |

## 在设备上运行项目

### Debian ARM64 终端

非 Lite 的 xtool 构建内置 Debian 13 ARM64 精简系统。第一次打开项目终端时从应用资源解压，启动 shell 无需联网。每个工作树分别保存自己的 Linux 软件包和主目录。可以先运行以下命令检查环境。

```sh
uname -m
cat /etc/os-release
pwd
```

预期架构为 `aarch64`。授权工作树映射到 `/workspace`，写入这里会改变项目文件。安装软件需要可用的软件源。LinuxRunner 在应用进程内解释 Linux 用户态程序，无需 JIT。内核模块、完整系统服务和部分系统调用不可用。

### 网页、应用预览和 IPA

可以在内置 WebKit 浏览器里查看网页，或把 SwiftUI、UIKit 交互预览放在聊天旁边。页面预览、IPA 测试和 IPA 安装各有一份按项目管理的清单。让模型把指定页面或构建产物加入对应清单，再从模拟器底部选择。

设备内编译、签名、安装和实际启动是四个独立步骤。原生编译需要启用相应工具链并准备兼容的 iPhoneOS SDK。签名需要有效证书和描述文件。看到预览或导出成功时，仍需在目标设备上验证安装与运行。

### 手机助手（实验性）

在 Sauger 窗口内短按悬浮球开始语音，再按一次停止。长按直接打开设置。每次开始都要核对当前窗格的中转站和模型，确认本机听写与整屏共享。选屏成功后，系统共享画面和转写文字才会随指令发送。

两种模式都需要 iOS 27 的系统整屏共享。原生版默认「混合操控」，另行确认触控后，检查本人设备的配对、本机回环和输入就绪状态，再打开系统选屏。配对截图只在本机复核。「仅共享」无需配对或回环，不执行触控。旧版仅查看用户保留该选择，长按可改用「混合操控」。可以手动开启 Sauger 的「本机回环」，也可使用兼容的外部回环。开始或停止语音、配对、恢复应用都不会切换 VPN。

**开始共享前，请核对接收画面的中转站。** 屏幕可能包含其他应用和通知。需要输入密码、处理支付或查看私人内容时，请先暂停共享。设备配对、后台运行、通知与灵动岛受系统版本、签名权限和硬件影响。详见[手机助手说明](docs/skyphone.md)。

## 数据与权限

- 文件和终端运行在本机。使用远程模型时，发送的消息、所选附件、工具返回的文件内容和已授权的屏幕图像可能离开设备。悬浮球语音使用本机听写，发送转写文字和已授权的画面。
- 已授权的工具可以直接改动项目。首次尝试自动执行时，建议先用示例项目或独立工作树，并检查每次变更。只想了解代码时可先用 `/plan`。
- 中转站密钥保存在系统钥匙串，默认仅限本机。iCloud 钥匙串同步可选。重装后能否自动恢复，取决于系统是否保留记录，以及新安装的应用能否访问原钥匙串组。详见[迁移、同步与清除](docs/relay-keychain.md)。

## 构建与安装

下表描述当前源码的构建选项。下载已有安装包时，请以该次构建的版本和组件清单为准。

| 构建配置 | 最低系统 | 主要能力 |
| --- | --- | --- |
| xtool Lite | iOS / iPadOS 17 | 聊天、项目管理和轻量命令，不含 Debian 运行时 |
| xtool 常规全量 | iOS / iPadOS 17 | Debian ARM64、原生 Git、WASI 和 Node.js Mobile，可按需启用 MDK 与 LiveProcess |
| xtool 手机助手原生全量 | iOS / iPadOS 27 | 使用 27.3 SDK 和配套依赖，增加手动本机回环、外部回环识别、设备配对与操控、SkyVoice |

- **从源码构建**　查看 [WSL 与 xtool 构建指南](xtool/README.md)、[原生开发工具链](docs/native-build.md)和 [GitHub Actions 工作流](.github/workflows/ios.yml)。不同构建入口启用的组件可能不同。
- **安装到设备**　未签名 IPA 需要签名后才能安装。包含扩展时，主应用和各扩展都需要匹配的标识与描述文件。原生版的主应用和 SkyPhoneTunnel 均需获准使用 Packet Tunnel Provider。启用 LiveProcess 时，全量版共需主应用和三个扩展的独立标识。
- **运行核心测试**　在仓库根目录执行 `swift test`。跨平台测试不覆盖设备触控、钥匙串重装恢复、麦克风、系统配对和签名安装。

## 文档

| 主题 | 指南 |
| --- | --- |
| 聊天 | [消息队列与恢复](docs/chat-queue.md) · [分支与回退](docs/chat-branches.md) · [搜索与引用](docs/chat-history-search-and-quotes.md) · [批注与可视化](docs/diff-review-and-chat-visuals.md) |
| Bot | [待办与验收](docs/bot-delivery.md) · [转交与恢复](docs/bot-items-016-018.md) · [本机自动化](docs/bot-local-automation.md) · [记忆](docs/bot-memory-tools.md) · [内置技能](docs/bot-builtin-skills-032-039.md) |
| 项目与执行 | [工作树布局](docs/project-layout.md) · [Linux 终端](docs/linux-terminal.md) · [工具权限](docs/turn-authorization.md) · [组件包](docs/component-pack-guide.md) |
| 交付 | [应用容器](docs/ipa-containers.md) · [本机安装](docs/local-install.md) · [文件分享](docs/file-share-link.md) |

[历史版本说明与旧版使用指南](README.history.md)

## 鸣谢

感谢以下项目的作者、维护者和贡献者。每一项都为 Sauger 提供了具体的代码、工具、运行环境或设计参考。

| 领域 | 项目与贡献 |
| --- | --- |
| 工作区与 Bot | [Orca](https://github.com/stablyai/orca) 的工作区设计、Bot 模板与头像素材。参见[素材来源声明](App/BotMascots/Orca-Bot-Assets-LICENSE.txt) |
| Linux 终端 | [LinuxRunner](https://github.com/mxhm11cr/LinuxRunner) 的 ARM64 解释器及兼容层，及其上游 [ios-linuxkit](https://github.com/rcarmo/ios-linuxkit) 和 [iSH](https://github.com/ish-app/ish) |
| Linux 用户空间 | [Debian](https://www.debian.org/) 与 [debuerreotype](https://github.com/debuerreotype/docker-debian-artifacts) 提供的 ARM64 根文件系统及软件包 |
| Git 与存储 | [libgit2](https://github.com/libgit2/libgit2)、[libgit2.xcframework](https://github.com/Lakr233/libgit2.xcframework)、[SQLite](https://sqlite.org/) 和 [zlib](https://zlib.net/) |
| 语言运行时 | [Go](https://go.dev/)、[wazero](https://github.com/tetratelabs/wazero)、[Yaegi](https://github.com/traefik/yaegi)、[Node.js Mobile](https://github.com/nodejs-mobile/nodejs-mobile)、[Runno](https://github.com/taybenlor/runno)、[CPython](https://github.com/python/cpython)、[QuickJS](https://bellard.org/quickjs/) 和 [WasmEdge](https://github.com/WasmEdge/WasmEdge) |
| 编译与前端预览 | [LLVM、Clang 与 LLD](https://llvm.org/)、[Swift](https://www.swift.org/)、[Rust 与 Miri](https://github.com/rust-lang/miri)、[LiveCodes](https://github.com/live-codes/livecodes)、[esbuild](https://github.com/evanw/esbuild)、[React 与 React DOM](https://github.com/facebook/react)、[Vue 与单文件组件编译器](https://github.com/vuejs/core) |
| iOS 构建与运行 | [xtool](https://github.com/xtool-org/xtool)、[Nyxian](https://github.com/emexlab/Nyxian)、[LLVM-On-iOS](https://github.com/emexlab/LLVM-On-iOS)、[LiveContainer](https://github.com/LiveContainer/LiveContainer) 和 [litehook](https://github.com/LiveContainer/litehook) |
| 手机助手 | [SkyPhone / CellUse](https://github.com/anandx/skydive-ios)、[Device Hub iOS](https://github.com/JaviSoto/device-hub-ios)、[idevice](https://github.com/jkcoxson/idevice)、[FluidAudio](https://github.com/FluidInference/FluidAudio) 与 SkyVoice 的语音模型贡献者 |

[第三方依赖与鸣谢明细](ACKNOWLEDGEMENTS.md) 按模块列出库、上游来源和许可信息。另见[语言运行时声明](Engine/notices)、[应用容器来源](Notices/LiveContainer/README.txt)和[手机助手来源](Notices/SkyPhone/SAUGER.md)。

## 许可证

Sauger 采用 [GNU Affero General Public License v3.0 或更高版本](LICENSE)。第三方代码、工具链、模型与素材各自沿用其许可条款。
