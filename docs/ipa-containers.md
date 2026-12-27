# 模拟器中的 IPA 副本

进入项目，打开右上角的模拟器，切到「IPA」。此页只管理你有权使用的开发包。源码交互预览仍在「应用」页。

- 点「从文件导入 IPA」，在系统文件选择器中选择自己的文件。也可展开「本项目构建产物」，直接点选项目根目录下 `NativeBuild-<UUID>/` 中的 IPA。两种操作都会先校验，再保存独立副本。
- 展开一条副本记录可查看来源、导入时间、标识、版本、主程序、最低系统版本、文件数量、大小、签名字段和 SHA-256。出现签名字段不代表系统信任、已验签或可以安装。
- 「校验副本」核对导入时的 SHA-256。「重新导出 IPA」先复核同一份数据，再由你选择保存位置。导出不会重新打包或签名。删除需再次确认，只移除选中的副本。相同 Bundle ID 的多次导入相互独立。
- 「本机能力」展示模拟器环境和启动限制。「重新检测」使用已有的环境探测。导入和导出不读取私钥，不授予 Agent 新工具、跨项目文件权限或签名权限，也不会自动启动内容。

## 接受范围和存储

支持普通单卷 ZIP32 的 Store 与 Deflate。上限为压缩包 128 MiB、单项 64 MiB、解包总量 256 MiB、8192 项、32 层路径。逐项核对中央目录、本地文件头、数据范围、大小及 CRC32，在内存中检查条目，拒绝链接、特殊节点、重复和穿越路径。只接受一个顶层 `Payload/*.app`，解析其 Info.plist，核对主程序为单架构 iPhoneOS arm64 可执行 Mach-O。通用二进制、多卷、加密 ZIP 和超出限制的包无法导入。此检查不证明包的来源，也不代替开发签名验证。

原包和记录保存在 Sauger 私有的 Application Support 下，按工作区和每次导入生成的 UUID 分开。包内文件名不会成为磁盘路径。存储按工作区位置关联，移动项目后可能看不到旧位置的副本。可用时，使用同一工作区 `app_runtime` 的内存构建记录比对 SHA-256。应用重启或构建记录过期后，仍可从构建目录选择文件，此时以本次导入的摘要为基准。

## 原生启动边界与上游对照

对照了 Nyxian 0.11.4 的 [ApplicationManagement](https://github.com/emexlab/Nyxian/blob/0.11.4/Nyxian/UI/Settings/ApplicationManagement.swift)、[NXBuilder](https://github.com/emexlab/Nyxian/blob/0.11.4/Nyxian/LindChain/IDEBuilder/NXBuilder.swift) 及 [LiveProcess 声明](https://github.com/emexlab/Nyxian/blob/0.11.4/LiveProcess/Info.plist)。其导出和运行使用不同流程，应用管理和运行涉及自有工作区及宿主扩展。它们没有提供满足普通开发签名、仅公开 API、离线、无额外权限这些条件的完整原生 App 启动路径。

0.11.4 上述两个 Swift 文件标注 AGPL-3.0-or-later。核对主分支快照 `828af864` 时，[应用管理](https://github.com/emexlab/Nyxian/blob/828af864d553c8235ce00b79f447da2b61a918e2/Nyxian/UI/Settings/ApplicationManagement.swift)和[构建器](https://github.com/emexlab/Nyxian/blob/828af864d553c8235ce00b79f447da2b61a918e2/Nyxian/LindChain/IDEBuilder/NXBuilder.swift)均标注 [EPSL 1.2](https://github.com/emexlab/Nyxian/blob/828af864d553c8235ce00b79f447da2b61a918e2/LICENSES/EPSLv1.2.txt)，其再分发条款要求预先取得书面许可。这里仅参考用户流程，独立实现管理界面和存储，复用 Sauger 自有的 ZIP、Mach-O、构建记录与能力报告。未复制 Nyxian 管理或执行代码，未增加上游二进制依赖。

Apple 的[代码签名要求](https://support.apple.com/guide/security/app-code-signing-process-sec7c917bf14/web)和[运行时安全模型](https://support.apple.com/guide/security/security-of-runtime-process-sec15bfe098e/web)分别约束可执行代码和进程权限。正常开发签名本身没有提供沙盒内安装、托管或启动独立 App 的接口。[MarketplaceKit 分发流程](https://developer.apple.com/support/alternative-app-marketplace-in-the-eu/)涉及专门授权、分发服务器和公证，也不适用于此离线场景。完整原生启动仍未实现。没有创建模拟进程、原生窗口、停止或重跑按钮，也没有把预览、导出或跳转写成成功启动。

## 本地回归

运行 `swift test --filter IPAContainerTests`。可将 `SAUGER_CONTAINER_FIXTURE` 指向自己在隔离目录中制作的未签名 UIKit 样例 IPA，含主程序和 Info.plist 两项，应用标识为 `local.sauger.sample`，最低 iOS 17.0。此样例仅用于解析，不会运行。真机手动检查时，分别从文件选择器和项目产物导入，重新导出并核对摘要，在两个项目间切换，取消一次删除，再确认删除单个副本，检查原文件与其他副本保持不变。
