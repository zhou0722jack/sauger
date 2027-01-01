# 本机 Linux 终端

完整 xtool 包默认使用 LinuxRunner 的 ARM64 指令解释器、用户态内核与 Debian 13.8 trixie-slim。在应用进程内解释 guest ELF。无需 WSL、服务器、系统 shell、JIT 权限或额外应用。普通 SwiftPM、Xcode 源码目标和 xtool Lite 保留轻量命令。原生 iOS 构建继续使用原有工具链。

## 使用

项目全屏和分屏终端打开时自动进入 Debian Bash。同一 PTY 中保留当前目录、变量和正在运行的前台程序。选择「切换轻量终端」挂起会话，执行项目 Git 等轻量命令，再点「恢复」返回原会话。缺少 Linux 资源或启动失败时，终端会说明原因并提供轻量输入框，输入 `help` 查看可用命令。

```sh
uname -m                  # aarch64
dpkg --print-architecture # arm64
apt-get update
apt-get install -y python3
python3 -m http.server 8000 --bind 127.0.0.1
```

资源缺失、校验或启动失败时可以继续使用轻量命令。系统不会改用其他环境重放命令。

前台 HTTP 服务启动后，可在终端选择监听端口打开内置 WebKit 预览。会话实际监听的 IPv4 回环地址才会列出。不要在项目根目录对不可信客户端发布服务。iOS 进入后台后可暂停执行，停止或结束前台会话会同时终止其子进程。挂起终端界面仅释放控制权，进程仍在运行。应用进程退出后 PTY 不会恢复，已安装的软件包和 Linux 文件仍在。

普通项目模型与获准写入绑定项目的 Bot 通过 `exec_command` 直接执行上述命令，每次使用独立的 `/bin/sh -c`（Debian dash）。仍兼容 `linux <命令>`，单独 `linux` 开启交互 PTY。`environment_info` 标明当前后端。项目 `git` 走宿主接口，`run`、`swift`、`objc`、`test-python` 和 `help` 继续用内置实现。用 `lite <命令>` 明确选择轻量命令。缺少 Linux 时默认提供轻量命令，Linux 启动失败时提示备用入口，不自动重跑。iOS 编译、签名和模拟器继续使用已授权的 `native_build`、`app_runtime` 等专用工具。

用 `write_stdin` 传原始字符串，发送一行须含换行符。空字符串读取下一段，直到收到 exit_code。前台程序可接收 Ctrl-C、Ctrl-D 等控制字节，强制停止通过宿主停止操作完成。单次最多 4095 字节输入。每个 PTY 最多保留 256 KiB 未读输出，超限提示截断。一个调用方至多同时控制四个新启动的 Linux 会话，全局至多十六个。数字会话 ID 本身不授予访问权。

用户终端可以接管当前工作树中的模型 PTY。接管期间模型无法读写，用户确认交还后模型才可继续，用户未读取的缓冲内容会被丢弃。交还不会撤销已经写入的文件、环境变量或子进程。用户自行启动的终端不交给模型。请勿在共享 Linux 环境中存放令牌、SSH 私钥或其他秘密。

## 文件与权限

- 授权工作树直接映射在 /workspace。新容器布局映射 main，旧仓库、链接工作树和普通项目映射当前工作目录。使用独立的目录描述符逐级打开路径，拒绝符号链接、硬链接文件、特殊文件以及 .git、.env、.ssh、.npmrc、私钥等敏感名称。允许直接修改普通项目文件。项目 Git 操作继续用轻量终端的原生 git 接口。guest 中的 Git 可操作 /root 下单独的 Linux 仓库。
- Linux 包、/root 和 /tmp 属于当前工作树的持久 fakefs。Debian 存储在 Application Support/SaugerDebian-arm64-v1。按项目标识和目录身份分开，不读取或删除其他发行版的旧根。初始包压缩后约 30 MiB，每个工作树首次展开约 100 MiB，安装包和 APT 索引另需空间。替换、重建或改名后可能使用新环境。包和项目文件在同一授权范围的用户与模型之间共享。不会把宿主环境变量、钥匙串、剪贴板、照片或父目录挂给 guest。
- 上游任务结构增加工作树与会话标识，派生进程继承。限制进程查询、信号、PTY 和挂载，关闭 guest 的 mount、umount、ptrace 与全局内核日志入口。服务绑定在回环地址，guest 对 IPv4 回环的访问限定为本工作树登记的监听端口。普通 Linux 有外网能力。运行程序与宿主位于同一 iOS 进程，仍需信任所运行的软件，不能把解释器当作隔离恶意原生代码的虚拟机。
- 独立 Bot 和可写子代理只获得受限的 Debian ARM64 检查环境。副本的 Shell 必须由宿主交付匹配的 ParallelWorkspace，独立 Bot 必须使用 UUID 对应的 BotWorkspaces 目录。每次创建全新临时根，只把一份通过权限、路径、文件类型、大小和 UTF-8 校验的文本副本投影为 /workspace/input。命令与路径不拼接。模型可直接执行 `uname -m`、`check FILE`（dash -n 语法检查）、`wc -l FILE`、`test -s FILE`、`sha256sum FILE`。独立 Bot 的用户终端保留轻量模式，手动使用 `linux` 前缀调用检查。受限 Linux 禁用 guest socket，禁止交互、接管、持久化和写回，15 秒超时。可写子代理仍可用原有的单条固定参数轻量运行或测试命令。只读角色不开放执行。
- LinuxRunner 自己提供线程局部跳转状态与进程级 SIGUSR1 处理函数，使用 SIGUSR1 唤醒被阻塞的 guest 线程，并忽略 SIGPIPE。与 Go、原生运行器共存时需要真机回归。上游未实现全部 Linux 系统调用。文件监视、调试器、容器、完整后台守护服务和原生扩展无兼容保证。

## 构建与复核

在仓库根目录使用现有 PowerShell 入口。原生工具链和 LiveProcess 开关可按构建目标选择，非 Lite 自动包含 Linux。Linux 构建需要 Python 3.11+（建议 Ubuntu 24.04 的 3.12）、patch、curl、Clang、LLD、llvm-ar、系统 GPL 文本和 xtool 对应的 iPhoneOS SDK。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\xtool\build.ps1 -Nyxian -LiveProcess
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\xtool\build.ps1 -Nyxian -LiveProcess -Verify
```

xtool/arm64.py 每次核验 LinuxRunner 和 Debian OCI 层的 SHA-256，应用 xtool/linux/arm64.patch。按上游 meson.build 的 ARM64 配置编译真实 vDSO、CPU 偏移、解释器汇编和用户态内核。不定义 ISH_JIT，不编译 jit.c、图形设备或应用层，不注册原生执行程序。仅链接 LinuxRunner 的 runner.a。Debian.gz 仅存普通文件与目录，符号链接编码为 fakefs 数据，perl 硬链接展开为副本。首次部署先校验包内摘要，再解压到临时目录，最后原子移入持久位置。解压限额为 128 MiB。

`xtool/linux/runner-init.patch` 和 `migration.patch` 在挂载时检查 SQLite 完整性、版本、表结构、路径与元数据。迁移与语句准备在同一事务中进行，失败时回滚并释放资源。保留逻辑 inode，不根据宿主文件号变化重建硬链接。无法打开时报告错误，保留原根与其他会话。此保护覆盖打开时的损坏，不保证能恢复运行中发生的磁盘故障。

### ARM64 解释器单独验证

上游仅提供 AArch64 宿主汇编。在 Ubuntu x86_64 使用 QEMU user-mode 运行 AArch64 Linux 测试宿主，宿主内的 LinuxRunner 再解释 Debian ELF。QEMU 仅用于测试，不进入产品。使用独立目录，将 Ubuntu 的 libc6-arm64-cross、libc6-dev-arm64-cross、linux-libc-dev-arm64-cross、libgcc-13-dev-arm64-cross、libgcc-s1-arm64-cross、libsqlite3-dev:arm64、zlib1g-dev:arm64 解包到 `$work/sys`。使用 qemu-user-static 提供的 qemu-aarch64-static。

```bash
work=/tmp/sauger-arm64
python3 -B xtool/arm64.py "$work/arm" --cache "$work/cache" --linux-sysroot "$work/sys"
python3 -B xtool/test_arm64.py "$work/arm" --linux-sysroot "$work/sys" --qemu /usr/bin/qemu-aarch64-static
```

离线用例检查 guest UTC 与宿主时间一致、初始 APT 缓存为空、官方源和签名密钥仍在。追加 `--packages` 会在全新测试根联网，严格更新全部索引，安装 hello、Python 3 和 ca-certificates，再重开解释器检查持久性。QEMU 下需预留较长时间。交叉编译 iOS 归档时设置 SDKROOT 指向 iPhoneOS.sdk，运行第一条 Python 命令并去掉 `--linux-sysroot`。构建清单 linuxRunner 记录归档、来源、包清单及 Debian.gz 摘要，verify.py 检查种子、许可、清单和入口符号。

在原生 AArch64 Linux 上，测试归档、Debian.gz、Debian.sha256 和上一步生成的 arm64-probe 可供 SwiftPM 使用。保持普通构建的环境变量为空，只有测试时指定独立资源目录。

```bash
SAUGER_ARM64_TEST_ROOT="$work/arm" swift test --scratch-path "$work/swift" \
  --filter 'LinuxTerminalTests|ModelCommandTests|TurnAuthorizationTests|ChatRecoveryAuditTests|TerminalScreenTests'
```

## 已测边界

Ubuntu x86_64 + QEMU 测试宿主中，Debian 13.8 返回 aarch64、arm64 和 /dev/pts/0。独立编译的静态 ARM64 ELF 经头部校验后在 guest 中输出标记并退出 37。Bash 会话的变量、目录、窗口调整、Ctrl-C、Ctrl-D、输入和输出通过测试。同一内核同时挂载两个工作树，拒绝跨项目进程、PTY 和回环连接，允许同项目回环；受限模式拒绝创建 socket 和写入投影。外网 DNS 查询成功。此测试不覆盖 iOS 真机内存、网络策略、后台恢复及与其他运行器并发的信号行为。

在健康 Bash 会话运行期间，独立测试反复打开包含非数据库文本、空文件、截断数据库、错误表结构、迁移冲突、损坏的 stat 数据和未来版本号的七个临时根。每类尝试四次，均得到 -5 和空句柄，描述符数量未增长。原始数据库字节及测试文件不变，健康会话随后仍能接受输入。Swift 测试另验证连续打开损坏根不会重放模型命令，可以执行轻量命令，恢复测试库后可读原文件。

本轮 Swift 运行于 WSL，测试专用转发器将会话调用交给同一持久 QEMU 进程里的真实 ARM64 LinuxRunner。该转发器不进入应用。受限 Bot 和子代理返回 aarch64，`check` 调用 Debian 的 `/bin/sh -n`，错误脚本退出 2。真实 Agent 经 `write_stdin` 输入后收到退出码 0 和 17 的最终回执。iOS 26.5 SDK 交叉编译的最小未签名 Mach-O 探针单独链接 runner.a，检查了入口和 SIGUSR1 相关符号。链接器给出 iOS 平台支持警告。未在真机启动完整应用。

### Debian APT 与时间复核

2027-01-01 UTC 在同一台机器上复核。Windows、Ubuntu-xtool 与真实 Debian guest 的 UTC 一致。Windows 和 WSL 各自从 deb.debian.org 用 HTTP 与 HTTPS 获取三套 InRelease，均返回 200，按仓库分别比较 SHA-256 完全一致。trixie-updates 有效至 1 月 8 日 02:11:20 UTC，trixie-security 有效至 1 月 7 日 23:23:50 UTC。

旧种子把 Debian OCI 层内的三份 InRelease 缓存带到了新根。部署器只恢复内容和 fakefs 元数据，宿主文件修改时间是部署时刻。旧根的 APT 调试日志显示三次 `If-Modified-Since: Fri, 01 Jan 2027 05:00:12 GMT`，服务器均返回 304。APT 因而复用了 12 月 17 日签发、12 月 24 日过期的更新和安全仓库缓存。两种协议带相同条件直取也都收到 304。

新种子只跳过 `/var/lib/apt/lists/*_InRelease` 缓存，首次运行由 APT 下载已签名的元数据。保留原版 `/etc/apt/sources.list.d/debian.sources` 和密钥环，trixie 和 trixie-updates 仍使用 `http://deb.debian.org/debian`，trixie-security 使用 `http://deb.debian.org/debian-security`。没有修改系统时间、证书信任、仓库签名或有效期策略。修复作用于新部署，不改写既有持久根。

修复前后在同一测试网络中分别从空目录启动。旧种子重现退出 100。新种子从官方源重新下载三份 InRelease 与三份 ARM64 软件包索引，共 10.2 MB，`apt-get -o APT::Update::Error-Mode=any update` 退出 0。新根内的 InRelease 摘要与 Windows 和 WSL 直接获取的结果一致。iOS 与 AArch64 Linux 测试构建生成的 Debian.gz 摘要相同。

同一新根继续运行以下命令。安装 17 个包，退出 0，`dpkg --audit` 无异常，其中 OpenSSL 3.5.10 来自 trixie-security。分别重开两次解释器，均能运行 hello 2.10-5 和 Python 3.13.5，输出 `Hello, world!` 与 `aarch64 5050`。guest 通过 Python 默认 SSL 上下文启用证书和主机名校验，使用系统 CA 分别请求三个源的 HTTP 与 HTTPS InRelease，六次均为 200，按仓库比较摘要与宿主一致。QEMU 承载 LinuxRunner 的本轮测试中，更新约 6 分钟，安装约 16 分钟。这些时长仅供复现实验参考。

```sh
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends hello python3 ca-certificates
dpkg-query -W hello python3 ca-certificates
hello
python3 -c 'import platform; print(platform.machine(), sum(range(101)))'
```

## 来源与再分发

- [LinuxRunner f97a5264](https://github.com/mxhm11cr/LinuxRunner/tree/f97a5264a55344002222c26d5fa8732aac3c6f6c) 经 ios-linuxkit 派生自 iSH，源码归档 SHA-256 为 `be064792a774f79872934969272c24f4653756126a0685db8acf07b5cda717ff`。保留上游 GPLv3、LICENSE.IOS、来源和第三方声明。个别贡献的 GPLv2 授权不代表整个 LinuxRunner 都具有该授权。Notices/LinuxRunner 包含上游许可、来源、声明与 Debian 的 dpkg 清单，GPL 全文随 Notices/LinuxRunner 提供。
- [Debian 官方容器构建产物 arm64v8 trixie-slim](https://github.com/debuerreotype/docker-debian-artifacts/tree/c6456e3451089a15330de6fa33c75d47fa1ef247/trixie/slim/oci) 的 OCI 层 SHA-256 为 `9ecb652be573c707bd41b8b97f2597c2edd52a5ca421b966f5c8fc8a118ba6ed`。保留发行版中 78 个初始软件包的 dpkg 状态记录及 /usr/share/doc/*/copyright、/usr/share/common-licenses。各软件包按各自条款分发。根据 Source、Package、Version 从 [Debian Snapshot](https://snapshot.debian.org/package/) 归档对应源码。发布前还需随实际版本提供 LinuxRunner、Sauger 修改和各软件包所需的对应源码与构建说明。后续用户安装的包取自 Debian 仓库，不在初始包中。
