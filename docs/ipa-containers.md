# 模拟器中的 IPA 副本

在当前项目的聊天菜单选择「模拟器」。单台设备默认按适配尺寸的 85% 显示，短窗口会为按钮保留空间。底部从左到右可切换 iPhone 与 iPad、旋转、选择交互预览页面、选择 IPA 测试包、安装已验签的 IPA。切换机型、旋转和调整分屏尺寸会保留会话。再次选择「模拟器」会保留当前画面和运行状态。需要调整缩放、查看日志、停止运行或关闭分屏时，打开「交互预览」或「IPA 测试」，点左上角「项目运行」。

「交互预览」和「IPA 测试」分别按名称显示助手为当前项目登记的内容。打开模拟器不会自动运行扫描到的页面。请直接告诉助手要展示的页面或测试包。助手通过 app_runtime 的 preview_list、preview_upsert、preview_remove 和 ipa_test_list、ipa_test_upsert、ipa_test_remove 分别维护清单。同名更新会替换目标，移除清单项会保留源文件和 IPA 副本。选择时复核页面文件与类型，或校验 IPA 副本 ID、包标识、版本、构建号与完整 SHA-256。目标失效时请让助手更新清单。

「安装 IPA」只显示助手用 `ipa_install_upsert` 主动登记的已验签导出。项目构建历史和测试包不会自动加入。通过 `ipa_install_list` 查询，`ipa_install_remove` 移除，详见[安装清单与复验](local-install.md)。

- 选择「编译并原生运行」会编译、链接、打包并尝试在 LiveProcess 中运行当前项目源码。需要可用的运行环境和签名身份。
- 「签名与导出」提供[签名预检、导出和本机安装](local-install.md)，也可独立导出未签名包。
- 在「项目 IPA 副本」管理当前工作区的副本。通过聊天请求文件操作时，仍需用户继续操作系统面板。
- 点「从文件导入 IPA」，在系统文件选择器中选择自己的文件。校验后保存独立副本。要测试当前项目的指定导出，请让助手通过 `ipa_test_upsert` 登记。导入不会启动应用。需要运行时，在支持 LiveProcess 的构建中点按指定副本的「运行」。
- 展开一条副本记录可查看来源、导入时间、标识、版本、主程序、最低系统版本、文件数量、大小、签名字段和 SHA-256。出现签名字段不代表系统信任、已验签或可以安装。
- 「校验副本」核对导入时的 SHA-256。「重新导出 IPA」先复核同一份数据，再由你选择保存位置。导出不会重新打包或签名。「删除此副本」会移除所选副本及其运行数据，保留原始 IPA。相同 Bundle ID 的多次导入相互独立。运行前可展开副本核对 ID 和 SHA-256。重跑会重新比对同一副本的 ID 和摘要。
- 「本机能力」展示模拟器环境和启动限制。「重新检测」使用已有的环境探测。导入和导出不读取私钥，不会授予跨项目文件权限或签名权限，也不会自动启动内容。

## 接受范围和存储

支持普通单卷 ZIP32 的 Store 与 Deflate。上限为压缩包 512 MiB、单项 256 MiB、解包总量 1 GiB、8192 项、32 层路径。逐项核对中央目录、本地文件头、数据范围、大小及 CRC32，在内存中检查条目，拒绝链接、特殊节点、重复和穿越路径。只接受一个顶层 `Payload/*.app`，解析其 Info.plist，核对主程序为 iPhoneOS arm64 可执行 Mach-O，允许含 arm64 切片的 Fat 二进制。多卷、加密 ZIP 和超出限制的包无法导入。此检查不证明包的来源，也不代替开发签名验证。

对于新容器布局项目（`Documents/项目/<项目名>/{git, main, Builds, IPA}`），新导入的只读 `original.ipa` 与 `record.json` 真实保存在项目可见的 `IPA/<UUID>/` 目录下，随项目一起在「文件」App 中可见且不受 iOS 沙盒容器路径前缀变化影响；解包、Dylib 化与重签生成的 `Runtime/` 仍严格隔离在私有的 Application Support（`0700`、不参与备份）内。同时继续兼容读取旧版及迁移前已保存在 Application Support 中的历史 IPA 副本。对于旧布局或普通目录项目，继续沿用 Application Support 按工作区和 UUID 隔离存储。包内文件名不会成为磁盘路径。可用时，使用同一工作区 `app_runtime` 的内存构建记录比对 SHA-256。应用重启或构建记录过期后，已登记的测试副本仍可独立复核。

## 区分宿主准备、扩展加载和交互预览

如果 LiveProcess 的错误包含 `dlopen` 和 `file system sandbox blocked mmap()`，表示这次扩展从当前目录映射可执行代码时被系统拒绝，尚未进入应用。宿主能读取文件、完成重签和独立验签、通过 `F_CHECK_LV`，都不能证明扩展获准执行该文件。若随后收到 `-2`，这是扩展中断的回调值。单独出现 `-2` 时，无法据此判断沙盒、签名或崩溃原因。

Apple 的[运行时安全说明](https://support.apple.com/guide/security/security-of-runtime-process-sec15bfe098e/web)解释了沙盒和权限限制。[扩展数据共享说明](https://developer.apple.com/library/archive/documentation/General/Conceptual/ExtensibilityPG/ExtensionScenarios.html)介绍的共享容器用于授权数据访问，不授予执行导入代码的权限。遇到上述拒绝，请勿通过移动文件、反复重签或修改沙盒权限来尝试解决。

- 要直接操作自己的计数器，请让助手登记对应页面，再点「交互预览」按名称选择。它支持部分 SwiftUI 和 UIKit 控件。机型或方向切换保留会话。`panel_status` 中 `mode=interactive_preview` 表示源码预览，`launched_native_binary` 为假。
- 要以原生 App 验证，在 Xcode 中使用适用于该设备的开发签名安装运行，或对自己的工程按[签名和安装流程](local-install.md)导出并验签，再通过受支持的安装渠道在设备上独立启动。最终安装结果由系统决定。
- 用 `panel_status` 核对当前 `run_id`、`mode` 和 `ipa_id`。再用 `run_status`、`run_logs` 读取同一运行记录。宿主预检、原包复核、扩展启动、扩展加载、进程提前退出、场景激活分别诊断。`panel_status` 的 `window_mounted` 返回 `null`，表示宿主不检测窗口挂载状态。出现明确加载拒绝时优先保留该原因，附上已收到的退出码。没有加载诊断时不会从退出码推测拒绝原因。
- 复用运行缓存前会检查原包摘要、私有准备记录、签名证书指纹、Team ID 和独立验签结果。旧版缺少私有记录或缓存变化时会重新准备，并保留该副本的应用数据。可见记录和缓存状态都不保证已成功运行。运行失败时不会自动切换到其他同名 IPA 或以源码预览替代。

## 原生启动边界与上游对照

对照了 Nyxian 0.11.4 的 [ApplicationManagement](https://github.com/emexlab/Nyxian/blob/0.11.4/Nyxian/UI/Settings/ApplicationManagement.swift)、[NXBuilder](https://github.com/emexlab/Nyxian/blob/0.11.4/Nyxian/LindChain/IDEBuilder/NXBuilder.swift) 及 [LiveProcess 声明](https://github.com/emexlab/Nyxian/blob/0.11.4/LiveProcess/Info.plist)。其导出和运行使用不同流程，应用管理和运行涉及自有工作区及宿主扩展。它们没有提供满足普通开发签名、仅公开 API、离线、无额外权限这些条件的完整原生 App 启动路径。

0.11.4 上述两个 Swift 文件标注 AGPL-3.0-or-later。核对主分支快照 `828af864` 时，[应用管理](https://github.com/emexlab/Nyxian/blob/828af864d553c8235ce00b79f447da2b61a918e2/Nyxian/UI/Settings/ApplicationManagement.swift)和[构建器](https://github.com/emexlab/Nyxian/blob/828af864d553c8235ce00b79f447da2b61a918e2/Nyxian/LindChain/IDEBuilder/NXBuilder.swift)均标注 [EPSL 1.2](https://github.com/emexlab/Nyxian/blob/828af864d553c8235ce00b79f447da2b61a918e2/LICENSES/EPSLv1.2.txt)，其再分发条款要求预先取得书面许可。这里仅参考用户流程，独立实现管理界面和存储，复用 Sauger 自有的 ZIP、Mach-O、构建记录与能力报告。未复制 Nyxian 管理或执行代码，未增加上游二进制依赖。

Apple 的[代码签名要求](https://support.apple.com/guide/security/app-code-signing-process-sec7c917bf14/web)和[运行时安全模型](https://support.apple.com/guide/security/security-of-runtime-process-sec15bfe098e/web)分别约束可执行代码和进程权限。正常开发签名本身没有提供沙盒内安装、托管或启动独立 App 的接口。[MarketplaceKit 分发流程](https://developer.apple.com/support/alternative-app-marketplace-in-the-eu/)涉及专门授权、分发服务器和公证，也不适用于此离线场景。带 LiveProcess 的构建会尝试在扩展中运行。真机宿主和扩展要满足签名、团队与能力检查。首次运行从摘要复核后的快照解包，在独立运行目录转换 Mach-O、递归重签、独立验签及执行内核库验证。系统拒绝时请检查对应步骤。宿主在扩展启动成功、会话和 PID 有效、原生场景已激活、进程存活且未收到加载失败信息时报告原生运行中。窗口是否可见、是否在前台及触控能否命中均不参与判定。实际交互需在设备上验证。

iOS 的系统目录可能有不同拼写。打开项目产物时先解析工作区根目录并比较目录设备号和 inode，然后使用 openat 逐级拒绝项目中的符号链接。读取前后都核对普通文件、单链接、大小及文件身份，独占创建暂存文件，再复核 SHA-256。打开失败时仅显示来源、阶段和数字错误码。

## 本地回归

运行 `swift test --filter IPAContainerTests`。可将 `SAUGER_CONTAINER_FIXTURE` 指向自己在隔离目录中制作的未签名 UIKit 样例 IPA，含主程序和 Info.plist 两项，应用标识为 `local.sauger.sample`，最低 iOS 17.0。此样例仅用于解析，不会运行。真机手动检查时，从文件选择器导入并让助手登记指定项目测试包，重新导出并核对摘要，在两个项目间切换，确认导入后没有自动启动，再点按删除单个副本，检查原文件与其他副本保持不变。

在 iPad 上分别从「编译并原生运行」和 IPA 副本「运行」启动计数器。出现画面后连续点按至少 12 秒，检查跨过第 8 秒后计数仍变化。调整分屏大小、旋转屏幕，再切至后台并返回，确认同一会话仍可操作，日志没有窗口或触控失败提示。点「停止」确认画面退出，再重跑并让测试应用自行退出，核对退出码及运行状态。
