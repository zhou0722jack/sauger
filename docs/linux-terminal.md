# 本机 Alpine 终端

完整 xtool 包包含 iSH 的 i386 指令解释器、用户态内核和 Alpine 3.22.8 x86 初始文件系统。iPhone 运行 arm64 代码，在应用进程内解释 guest ELF。无需 WSL、服务器、系统 shell、JIT 权限或另一份 iSH 应用。普通 SwiftPM、Xcode 源码目标和 xtool Lite 保留轻量命令。原生 iOS 构建继续使用原有工具链。

## 使用

项目全屏和分屏终端打开时自动进入交互式 Alpine ash。同一 PTY 中保留当前目录、变量和正在运行的前台程序。选择「切换轻量终端」挂起会话，执行项目 Git 等轻量命令，再点「恢复」返回原会话。缺少 Linux 资源或启动失败时，终端会说明原因并提供轻量输入框，输入 `help` 查看可用命令。

```sh
uname -msr
apk add bash python3
python3 -m http.server 8000 --bind 127.0.0.1
```

前台 HTTP 服务启动后，可在终端选择监听端口打开内置 WebKit 预览。会话实际监听的 IPv4 回环地址才会列出。不要在项目根目录对不可信客户端发布服务。iOS 进入后台后可暂停执行，停止或结束前台会话会同时终止其子进程。挂起终端界面仅释放控制权，进程仍在运行。应用进程退出后 PTY 不会恢复，已安装的软件包和 Linux 文件仍在。

普通项目模型与获准写入绑定项目的 Bot 通过 `exec_command` 直接执行上述命令，每次使用独立的 `ash -c`。仍兼容 `linux <命令>`，单独 `linux` 开启交互 PTY。`environment_info` 标明当前后端。项目 `git` 走宿主接口，`run`、`swift`、`objc`、`test-python` 和 `help` 继续用内置实现。用 `lite <命令>` 明确选择轻量命令。缺少 Linux 时默认提供轻量命令，Linux 启动失败时提示备用入口，不自动重跑。iOS 编译、签名和模拟器继续使用已授权的 `native_build`、`app_runtime` 等专用工具。

用 `write_stdin` 传原始字符串，发送一行须含换行符。空字符串读取下一段，直到收到 exit_code。前台程序可接收 Ctrl-C、Ctrl-D 等控制字节，强制停止通过宿主停止操作完成。单次最多 4095 字节输入。每个 PTY 最多保留 256 KiB 未读输出，超限提示截断。一个调用方至多同时控制四个新启动的 Linux 会话，全局至多十六个。数字会话 ID 本身不授予访问权。

用户终端可以接管当前工作树中的模型 PTY。接管期间模型无法读写，用户确认交还后模型才可继续，用户未读取的缓冲内容会被丢弃。交还不会撤销已经写入的文件、环境变量或子进程。用户自行启动的终端不交给模型。请勿在共享 Linux 环境中存放令牌、SSH 私钥或其他秘密。

## 文件与权限

- 授权工作树直接映射在 /workspace。新容器布局映射 main，旧仓库、链接工作树和普通项目映射当前工作目录。使用独立的目录描述符逐级打开路径，拒绝符号链接、硬链接文件、特殊文件以及 .git、.env、.ssh、.npmrc、私钥等敏感名称。允许直接修改普通项目文件。项目 Git 操作继续用轻量终端的原生 git 接口。Alpine 中的 Git 可操作 /root 下单独的 Linux 仓库。
- Linux 包、/root 和 /tmp 属于当前工作树的持久 fakefs。存储在 Application Support/SaugerLinux-v1 下，按项目标识和目录身份分开。替换、重建或改名后可能使用新环境。包和项目文件在同一授权范围的用户与模型之间共享。不会把宿主环境变量、钥匙串、剪贴板、照片或父目录挂给 guest。
- 上游任务结构增加工作树与会话标识，派生进程继承。限制进程查询、信号、PTY 和挂载，关闭 guest 的 mount、umount、ptrace 与全局内核日志入口。服务绑定在回环地址，guest 对 IPv4 回环的访问限定为本工作树登记的监听端口。普通 Linux 有外网能力。运行程序与宿主位于同一 iOS 进程，仍需信任所运行的软件，不能把解释器当作隔离恶意原生代码的虚拟机。
- 独立 Bot 和可写子代理只获得受限执行能力。副本的 Shell 必须由宿主交付匹配的 ParallelWorkspace，独立 Bot 必须使用 UUID 对应的 BotWorkspaces 目录。每次创建全新临时根，只把一份通过权限、路径、文件类型、大小和 UTF-8 校验的文本副本投影为 /workspace/input。命令与路径不拼接。模型可直接执行 `uname -m`、`check FILE`（ash -n 语法检查）、`wc -l FILE`、`test -s FILE`、`sha256sum FILE`。独立 Bot 的用户终端保留轻量模式，手动使用 `linux` 前缀调用检查。受限 Linux 禁用 guest socket，禁止交互、接管、持久化和写回，15 秒超时。可写子代理仍可用原有的单条固定参数轻量运行或测试命令。只读角色不开放执行。
- iSH 使用进程级 SIGUSR1 唤醒被阻塞的 guest 线程，并忽略 SIGPIPE。与 Go、原生运行器共存时需要真机回归。上游未实现全部 Linux 系统调用。文件监视、调试器、容器、完整后台守护服务和原生扩展无兼容保证。

## 构建与复核

在仓库根目录使用现有 PowerShell 入口。原生工具链和 LiveProcess 开关可按构建目标选择，非 Lite 自动包含 Linux。Linux 构建需要 Python 3.11+（建议 Ubuntu 24.04 的 3.12）、patch、curl、Clang、LLD、llvm-ar、系统 GPL 文本和 xtool 对应的 iPhoneOS SDK。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\xtool\build.ps1 -Nyxian -LiveProcess
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\xtool\build.ps1 -Nyxian -LiveProcess -Verify
```

xtool/ish.py 先核对两个上游压缩包的 SHA-256，缓存命中时也重新核对。它应用 xtool/linux/embed.patch 和 xtool/linux/mmap.patch，依照上游 meson.build 的 kernel=ish 和 engine=asbestos 选择源文件，编译 i386 Linux VDSO、按目标 ABI 生成 CPU 偏移量、编译 arm64 汇编与 C 代码并归档。初始系统转换为无宿主链接的 Alpine.gz，内含 fakefs 的 data 与 meta.db。首次部署先校验包内摘要、写入暂存目录，再原子移入持久位置。构建清单记录源码、静态库与种子摘要。verify.py 检查打包文件、许可、摘要与入口符号。

在 Ubuntu x86_64 可单独运行以下验证，依赖 libsqlite3-dev、zlib1g-dev 与上述工具。没有开发头时，可从所选 SDK 单独复制公开 sqlite3.h 到临时目录并为 host 构建设置 CPATH，仍链接 Ubuntu 的 libsqlite3.so.0。运行 host 测试时不要导出 iPhoneOS 的 SDKROOT。

```bash
work=/tmp/sauger-issue36
mkdir -p "$work/tests-temp"
python3 -B xtool/ish.py --host "$work/host" --cache "$work/cache"
python3 -B xtool/test_ish.py "$work/host"
TMPDIR="$work/tests-temp" SAUGER_ISH_TEST_ROOT="$work/host" \
  swift test -j 2 --scratch-path "$work/swift" --filter 'ModelCommandTests|LinuxTerminalTests|TurnAuthorizationTests|ShellExtrasTests'
python3 -B xtool/test_ish.py "$work/host" --packages --rounds 2
```

最后一条会让临时 guest 联网，通过 Alpine 的 APK 签名验证安装当前 v3.22 包。每轮使用新项目目录，每条命令启动独立的 iSH 测试进程。任一 Node/npm 检查失败则返回非零。主机仅作为测试解释器的编译和运行平台，产品链接的是 iOS arm64 归档。测试环境与真机的汇编后端、内存页大小、网络策略不同。

## 已测边界

x86_64 主机上的同源 iSH 启动 Alpine 3.22.8 后，Bash 5.2.37 数组、Git 2.49.1 仓库初始化与暂存、Python 3.12.16 计算均通过。Node 22.24.0 与 npm 11.6.4 曾间歇性退出 139 或报告 JavaScript 语法错误。上游这版内核的 do_mmap 遇到已占用的建议地址时，清除了地址变量，但仍使用旧页号。mmap.patch 让这种非固定映射重新寻找空闲区，保留 MAP_FIXED 语义。xtool/linux/tests/mmap-hint.c 使用两个匿名映射检查已有页面的地址与内容未被替换。该回归在修补前退出 1，修补后退出 0。

保留 /usr/local/bin/node 的 --jitless 和 --single-threaded 参数。修补后在独立进程重复检查 Node 表达式、npm --version、最小项目 npm test 以及 npm install --offline --no-audit --ignore-scripts --no-fund，四项均通过。测试脚本执行 node -e 'console.log(6*7)' 并校验结果 42，离线安装使用无外部依赖的 package.json，检查生成的 package-lock.json。此范围不覆盖依赖下载、安装钩子、原生扩展、V8 WebAssembly 或大型前端工程。

如果仍出现 132、139 或异常语法错误，先确认实际安装包对应的 build.json 中含 xtool/linux/mmap.patch，再在全新测试根执行上面的复核命令，保留 node --version、npm --version、命令及退出码。升级应用不需要删除现有 Linux 根目录。运行第三方工程时请从最小项目开始，确认其所需依赖和系统调用可用。

## 来源与再分发

- [iSH 官方源码，提交 35bf43d137364ebbbc155be7d1d7aa980b49333d](https://github.com/ish-app/ish/tree/35bf43d137364ebbbc155be7d1d7aa980b49333d)，压缩包 SHA-256 为 c1c034dee0ecd2656e2df6439963f1aa40cf2228b88105d88951246215937b93。对照上游 app/AppDelegate.m、app/TerminalViewController.m、app/Terminal.m、kernel/init.c 和 fs/tty.c 接入。只编译 C 内核、仿真器和 fakefs，界面继续使用 SwiftUI。
- [Alpine 官方 minirootfs 3.22.8 x86](https://dl-cdn.alpinelinux.org/alpine/v3.22/releases/x86/alpine-minirootfs-3.22.8-x86.tar.gz) 的 [发布摘要](https://dl-cdn.alpinelinux.org/alpine/v3.22/releases/x86/alpine-minirootfs-3.22.8-x86.tar.gz.sha256) 为 8e30123124a53fde96125d4c45818f1c20adfcc32c7de7bfb0e3bc7c1b4d8f6e。初始发行版固定，用户后续通过 apk 安装的包会随上游仓库更新。
- 应用 Notices/iSH 包含上游 LICENSE.md、LICENSE.IOS、GPLv3 与 GPLv2 文本、来源及 Alpine 安装清单。iSH 采用 GPLv3 与 LICENSE.IOS 附加条款，应用原有 AGPLv3 许可仍适用。对外分发时一并提供实际构建版本的 Sauger 源码、构建脚本、补丁、固定版本的 iSH 源码及各 Alpine 包按许可证要求提供的对应源码。可根据 alpine-packages.txt 的版本和提交从 [aports](https://gitlab.alpinelinux.org/alpine/aports) 及 [Alpine distfiles](https://distfiles.alpinelinux.org/distfiles/v3.22/) 归档复核。来源链接和清单不能代替对应源码交付。
