# 第三方依赖与鸣谢

感谢为 Sauger 提供代码、工具、发行版、模型和素材的维护者。项目首页的[鸣谢](README.md#鸣谢)按用途介绍了主要上游。下表便于在维护代码、复查构建或重新分发时找到具体来源。

阅读清单时，请先确认构建配置。构建机用到的工具、应用随包提供的组件、首次使用时下载的模型，以及用户在 Debian 中自行安装的软件，范围各不相同。版本以对应构建的清单、锁文件和资源摘要为准。许可原文与版权声明以各组件随附文件为准。

[构建工具](#构建工具) · [随包组件](#随包组件) · [终端和基础系统](#终端和基础系统) · [可选组件和按需资源](#可选组件和按需资源) · [手机助手](#手机助手) · [系统库](#系统库) · [来源参考和素材](#来源参考和素材)

## 构建工具

证据见 [CI 工作流](.github/workflows/ios.yml)、[xtool 构建入口](xtool/build.py)、[本地验证环境](xtool/README.md)、[手机助手工具链](SkyPhone/Validation/wsl.py) 和 [Xcode 工程生成脚本](SkyPhone/prepare.py)。表中标明“已验证”的版本仅指文档记录的环境。

<details>
<summary>构建、测试和归档工具（13 项）</summary>

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| GitHub Actions checkout | v6 · d23441a48e516b6c34aea4fa41551a30e30af803 | CI 检出源码 | [上游](https://github.com/actions/checkout) | [LICENSE](https://github.com/actions/checkout/blob/d23441a48e516b6c34aea4fa41551a30e30af803/LICENSE) |
| GitHub Actions setup-go | v6 · 924ae3a1cded613372ab5595356fb5720e22ba16 | CI 安装 Go 并缓存模块 | [上游](https://github.com/actions/setup-go) | [LICENSE](https://github.com/actions/setup-go/blob/924ae3a1cded613372ab5595356fb5720e22ba16/LICENSE) |
| GitHub Actions upload-artifact | v7.0.2 · cf430e030ddbb5b0abf93d22962f4752f3646cd9 | CI 上传未签名产物 | [上游](https://github.com/actions/upload-artifact) | [LICENSE](https://github.com/actions/upload-artifact/blob/cf430e030ddbb5b0abf93d22962f4752f3646cd9/LICENSE) |
| Xcode、iPhoneOS SDK | CI 使用 macos-26 镜像，Xcode 版本随镜像。原生助手用 27.3 SDK | xcodebuild、xcrun、模拟器和系统头文件 | [上游](https://developer.apple.com/xcode/) | [Apple 协议](https://developer.apple.com/support/terms/) |
| xtool | 已验证 1.26.0 | WSL 跨平台构建，读取 [模板](xtool/Package.swift.in) | [上游](https://github.com/xtool-org/xtool) | [MIT](https://github.com/xtool-org/xtool/blob/main/LICENSE.md) |
| Swift、SwiftPM | 已验证 Swift 6.4.4，根清单 tools 5.10 | 编译宿主、扩展及 [核心测试](Package.swift) | [Swift](https://github.com/swiftlang/swift) · [SwiftPM](https://github.com/swiftlang/swift-package-manager) | [Swift LICENSE](https://github.com/swiftlang/swift/blob/main/LICENSE.txt) |
| LLVM、Clang、LLD、llvm-ar | 随宿主工具链，独立版本未锁定 | C、汇编、交叉链接与静态库归档 | [上游](https://github.com/llvm/llvm-project) | [LLVM LICENSE](https://github.com/llvm/llvm-project/blob/main/llvm/LICENSE.TXT) |
| Go、cgo、标准库 | 1.27.5，模块声明 go 1.25.0 | 编译 iOS 静态引擎和非 Lite 的 go.wasm | [上游](https://go.dev/dl/) | [BSD-3-Clause](https://go.dev/LICENSE) |
| rustc、Cargo、rust-std | 1.95.0 | 原生助手构建机与 aarch64-apple-ios 目标 | [发行清单](https://static.rust-lang.org/dist/channel-rust-1.95.0.toml) | [Rust 许可清单](https://github.com/rust-lang/rust/tree/1.95.0/LICENSES) |
| XcodeGen | 未锁定 | 可选生成手机助手 Xcode 工程 | [上游](https://github.com/yonaskolb/XcodeGen) | [LICENSE](https://github.com/yonaskolb/XcodeGen/blob/master/LICENSE) |
| Python | ARM64 构建说明要求 3.11+ | 校验归档、准备资源、构建与验证 | [上游](https://www.python.org/) | [PSF](https://docs.python.org/3/license.html) |
| WSL 2、Ubuntu、PowerShell | WSL 2，发行版及 PowerShell 小版本未锁定 | [Windows 构建入口](xtool/build.ps1) | [WSL](https://github.com/microsoft/WSL) · [Ubuntu](https://ubuntu.com/) · [PowerShell](https://github.com/PowerShell/PowerShell) | 各发行版与宿主系统声明 |
| Bash、GNU patch、tar、Git、curl、unzip、zip、shasum | 随主机，未锁定 | 下载与检验、解包、补丁、归档及 [组件校验](scripts/validate-components.py) | [Bash](https://www.gnu.org/software/bash/) · [patch](https://www.gnu.org/software/patch/) · [tar](https://www.gnu.org/software/tar/) · [Git](https://git-scm.com/) · [curl](https://curl.se/) · [Info-ZIP](https://infozip.sourceforge.net/) · [shasum](https://metacpan.org/dist/Digest-SHA) | 以所在主机的实际工具及随附许可为准 |

</details>

## 随包组件

### Git 与 Go 引擎

核对 [Git 下载脚本](ci/prepare-git.sh)、[引擎脚本](ci/prepare-engine.sh)、[xtool 资源脚本](xtool/prepare.sh) 及两组模块清单和校验记录（[Engine](Engine/go.mod) / [go.sum](Engine/go.sum)，[gorunner](Engine/gorunner/go.mod) / [go.sum](Engine/gorunner/go.sum)）。Git 归档内的 [Licenses/LICENSE.txt](https://github.com/Lakr233/libgit2.xcframework/blob/upstream.22ebbe6b0404.1/LICENSE) 明列编入项，版本取自 `Headers/git2/version.h`。

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| libgit2.xcframework | upstream.22ebbe6b0404.1 | 以 XCFramework 提供静态库，含 Lite | [固定发行版](https://github.com/Lakr233/libgit2.xcframework/releases/tag/upstream.22ebbe6b0404.1) | MIT，归档 Licenses/LICENSE.txt |
| libgit2 | 1.9.8 · 22ebbe6b0404 | 原生 Git 操作 | [上游](https://github.com/libgit2/libgit2/tree/22ebbe6b0404) | GPLv2 含链接例外，Licenses/libgit2-COPYING.txt |
| xdiff | 随 libgit2 1.9.8 | 差异计算，静态编入 | [上游](https://github.com/libgit2/libgit2/tree/22ebbe6b0404/deps/xdiff) | LGPL-2.1-or-later，libgit2-COPYING.txt |
| sha1dc | 随 libgit2 1.9.8 | SHA-1 冲突检测，静态编入 | [上游](https://github.com/cr-marcstevens/sha1collisiondetection) | MIT，libgit2-COPYING.txt |
| wildmatch、git_fs_path_basename_r | 随 libgit2 1.9.8 | 通配与路径处理，静态编入 | [上游](https://github.com/libgit2/libgit2) | BSD，libgit2-COPYING.txt |
| `xoroshiro256**` | 随 libgit2 1.9.8 | 伪随机数实现，静态编入 | [上游](https://github.com/libgit2/libgit2) | 公有领域，libgit2-COPYING.txt |
| llhttp | [9.2.1](https://github.com/libgit2/libgit2/blob/22ebbe6b0404/deps/llhttp/llhttp.h) | HTTP 解析器，静态编入 | [上游](https://github.com/nodejs/llhttp) | MIT，Licenses/llhttp-LICENSE-MIT.txt |
| github.com/tetratelabs/wazero | v1.12.0 | Engine 直接引入，解释执行 WebAssembly 和 WASI | [上游](https://github.com/tetratelabs/wazero/tree/v1.12.0) | [Apache-2.0](https://github.com/tetratelabs/wazero/blob/v1.12.0/LICENSE) |
| github.com/evanw/esbuild | v0.25.12 | Engine 直接引入 Go API，处理前端源码 | [上游](https://github.com/evanw/esbuild/tree/v0.25.12) | [MIT](https://github.com/evanw/esbuild/blob/v0.25.12/LICENSE.md) |
| golang.org/x/sys | v0.44.0 | go.mod 标为 indirect，[Unix 代码](Engine/live_unix.go) 直接导入 unix | [上游](https://github.com/golang/sys/tree/v0.44.0) | [BSD-3-Clause](https://github.com/golang/sys/blob/v0.44.0/LICENSE) |
| github.com/traefik/yaegi | v0.16.1 | gorunner 直接引入 interp、stdlib，编入 go.wasm | [上游](https://github.com/traefik/yaegi/tree/v0.16.1) | [Apache-2.0](https://github.com/traefik/yaegi/blob/v0.16.1/LICENSE) |
| golang.org/x/sys | v0.0.0-20220715151400-c0bba94af5f8 | 仅 go.sum 的 go.mod 校验行，未选中该版本 | [上游](https://github.com/golang/sys/tree/c0bba94af5f8) | [历史 LICENSE](https://github.com/golang/sys/blob/c0bba94af5f8/LICENSE) |

Go 1.27.5 的 [标准库 vendor 清单](https://github.com/golang/go/blob/go1.27.5/src/vendor/modules.txt) 另含下列模块。其中 crypto、net、text在 go.wasm 中可辨认包名。该清单与应用自身的 go.mod 分开解析。

<details>
<summary>Go 标准库自带的外部模块（4 项）</summary>

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| golang.org/x/crypto | v0.52.1-0.20260526024921-9beb694f9766 | 标准库内部依赖，go.wasm 中可辨认 | [源码](https://github.com/golang/go/tree/go1.27.5/src/vendor/golang.org/x/crypto) | [LICENSE](https://github.com/golang/go/blob/go1.27.5/src/vendor/golang.org/x/crypto/LICENSE) |
| golang.org/x/net | v0.55.1-0.20261201025511-4a8894ccf416 | 标准库内部依赖，go.wasm 中可辨认 | [源码](https://github.com/golang/go/tree/go1.27.5/src/vendor/golang.org/x/net) | [LICENSE](https://github.com/golang/go/blob/go1.27.5/src/vendor/golang.org/x/net/LICENSE) |
| golang.org/x/sys | v0.45.0 | 标准库 vendor 清单含 cpu 子包，未确认目标链接 | [源码](https://github.com/golang/go/tree/go1.27.5/src/vendor/golang.org/x/sys) | [LICENSE](https://github.com/golang/go/blob/go1.27.5/src/vendor/golang.org/x/sys/LICENSE) |
| golang.org/x/text | v0.37.0 | 标准库内部依赖，go.wasm 中可辨认 | [源码](https://github.com/golang/go/tree/go1.27.5/src/vendor/golang.org/x/text) | [LICENSE](https://github.com/golang/go/blob/go1.27.5/src/vendor/golang.org/x/text/LICENSE) |

</details>

### Node.js Mobile

非 Lite 配置嵌入 [NodeMobile v18.20.4](https://github.com/nodejs-mobile/nodejs-mobile/releases/tag/v18.20.4) 的 iOS arm64 动态库。[xtool 处理脚本](xtool/node_mobile.py) 校验处理前后摘要。下表按该切片的版本字符串、符号或内置脚本名与 [版本字段](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/src/node_metadata.cc) 和 [完整声明](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE) 交叉核对。仅列出有对应证据的部分。ICU、ittapi、npm、Corepack、上游工具和测试夹具等仅凭声明无法确认随包。

<details>
<summary>框架及可辨识的内部组件（28 项）</summary>

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| Node.js Mobile | v18.20.4 | 嵌入 NodeMobile.framework，Node.js 18.20.4 | [仓库](https://github.com/nodejs-mobile/nodejs-mobile) | [MIT 与第三方声明](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE) |
| Acorn | 8.11.3 | JavaScript 解析 | [固定源码](https://github.com/nodejs-mobile/nodejs-mobile/tree/v18.20.4/deps/acorn) | [LICENSE 第 54 行](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE#L54) |
| c-ares | 1.28.1 | 异步 DNS | [固定源码](https://github.com/nodejs-mobile/nodejs-mobile/tree/v18.20.4/deps/cares) | [LICENSE 第 79 行](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE#L79) |
| cjs-module-lexer | 1.2.2 | CommonJS 导出分析 | [固定源码](https://github.com/nodejs-mobile/nodejs-mobile/tree/v18.20.4/deps/cjs-module-lexer) | [LICENSE 第 107 行](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE#L107) |
| libuv | 1.44.2 | 事件循环及异步 I/O | [固定源码](https://github.com/nodejs-mobile/nodejs-mobile/tree/v18.20.4/deps/uv) | [LICENSE 第 651 行](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE#L651) |
| llhttp | 6.1.1 | HTTP 解析 | [固定源码](https://github.com/nodejs-mobile/nodejs-mobile/tree/v18.20.4/deps/llhttp) | [LICENSE 第 710 行](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE#L710) |
| undici | 5.28.4 | HTTP 客户端 | [固定源码](https://github.com/nodejs-mobile/nodejs-mobile/tree/v18.20.4/deps/undici) | [LICENSE 第 747 行](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE#L747) |
| OpenSSL | 3.0.13+quic | TLS | [固定源码](https://github.com/nodejs-mobile/nodejs-mobile/tree/v18.20.4/deps/openssl) | [LICENSE 第 1012 行](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE#L1012) |
| Punycode.js | 2.1.0 | 域名编码 | [固定源码](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/lib/punycode.js) | [LICENSE 第 1192 行](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE#L1192) |
| V8 | 10.2.154.26-node.37 | JavaScript 引擎 | [固定源码](https://github.com/nodejs-mobile/nodejs-mobile/tree/v18.20.4/deps/v8) | [LICENSE 第 1216 行](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE#L1216) |
| SipHash | 随 v18.20.4 | V8 内部哈希 | [固定源码](https://github.com/nodejs-mobile/nodejs-mobile/tree/v18.20.4/deps/v8/src/third_party/siphash) | [LICENSE 第 1281 行](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE#L1281) |
| zlib | 1.3.0.1-motley | 压缩，版本字段取自 Node 元数据 | [固定源码](https://github.com/nodejs-mobile/nodejs-mobile/tree/v18.20.4/deps/zlib) | [LICENSE 第 1292 行](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE#L1292) |
| simdutf | 5.2.4 | 字符编码转换 | [固定源码](https://github.com/nodejs-mobile/nodejs-mobile/tree/v18.20.4/deps/simdutf) | [LICENSE 第 1319 行](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE#L1319) |
| ada | 2.7.8 | URL 解析 | [固定源码](https://github.com/nodejs-mobile/nodejs-mobile/tree/v18.20.4/deps/ada) | [LICENSE 第 1341 行](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE#L1341) |
| minimatch | 随 v18.20.4 | 通配符匹配 | [固定源码](https://github.com/nodejs-mobile/nodejs-mobile/tree/v18.20.4/deps/minimatch) | [LICENSE 第 1363 行](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE#L1363) |
| balanced-match、brace-expansion | 随 v18.20.4 内置 minimatch | 匹配与花括号展开 | [打包源码](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/deps/minimatch/index.js) | [balanced-match](https://www.npmjs.com/package/balanced-match) · [brace-expansion](https://www.npmjs.com/package/brace-expansion) |
| nghttp2 | 1.61.0 | HTTP/2 | [固定源码](https://github.com/nodejs-mobile/nodejs-mobile/tree/v18.20.4/deps/nghttp2) | [LICENSE 第 1832 行](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE#L1832) |
| large_pages | 随 v18.20.4 | 大页支持源码痕迹，设备启用情况未证实 | [固定源码](https://github.com/nodejs-mobile/nodejs-mobile/tree/v18.20.4/src/large_pages) | [LICENSE 第 1859 行](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE#L1859) |
| caja | 随 v18.20.4 | 内建对象冻结逻辑 | [固定源码](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/lib/internal/freeze_intrinsics.js) | [LICENSE 第 1882 行](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE#L1882) |
| brotli | 1.0.9 | 压缩，版本来自该标签头文件 | [固定源码](https://github.com/nodejs-mobile/nodejs-mobile/tree/v18.20.4/deps/brotli) | [LICENSE 第 1900 行](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE#L1900) |
| HdrHistogram | [0.11.8](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/deps/histogram/include/hdr/hdr_histogram_version.h) | 性能直方图 | [固定源码](https://github.com/nodejs-mobile/nodejs-mobile/tree/v18.20.4/deps/histogram) | [LICENSE 第 1923 行](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE#L1923) |
| node-heapdump | 随 v18.20.4 | 堆快照辅助代码 | [固定源码](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/src/heap_utils.cc) | [LICENSE 第 2001 行](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE#L2001) |
| rimraf | 随 v18.20.4 | 递归移除辅助代码 | [固定源码](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/lib/internal/fs/rimraf.js) | [LICENSE 第 2038 行](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE#L2038) |
| uvwasi | 0.0.19 | WASI 接口 | [固定源码](https://github.com/nodejs-mobile/nodejs-mobile/tree/v18.20.4/deps/uvwasi) | [LICENSE 第 2057 行](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE#L2057) |
| ngtcp2 | 1.3.0 | QUIC 相关符号 | [固定源码](https://github.com/nodejs-mobile/nodejs-mobile/tree/v18.20.4/deps/ngtcp2/ngtcp2) | [LICENSE 第 2082 行](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE#L2082) |
| nghttp3 | 0.7.0 | HTTP/3 相关符号 | [固定源码](https://github.com/nodejs-mobile/nodejs-mobile/tree/v18.20.4/deps/ngtcp2/nghttp3) | [LICENSE 第 2108 行](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE#L2108) |
| node-fs-extra | 随 v18.20.4 | 文件复制辅助代码 | [固定源码](https://github.com/nodejs-mobile/nodejs-mobile/tree/v18.20.4/lib/internal/fs/cp) | [LICENSE 第 2134 行](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE#L2134) |
| base64 | 0.5.2 | Base64 编解码 | [固定源码](https://github.com/nodejs-mobile/nodejs-mobile/tree/v18.20.4/deps/base64/base64) | [LICENSE 第 2153 行](https://github.com/nodejs-mobile/nodejs-mobile/blob/v18.20.4/LICENSE#L2153) |

</details>

### WASI 语言资源

非 Lite 的 [iOS 内嵌清单](Engine/embedded_ios.go) 含 7 个文件。除 go.wasm 外，其余 6 个来自 [Runno 资源脚本](ci/prepare-languages.py)。[Lite 清单](Engine/embedded_ios_lite.go) 为空。以下版本写作“随”的条目以容器版本定位，未推定库自身版本。

<details>
<summary>基础语言与运行库（11 项）</summary>

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| @runno/sandbox | 0.10.3 | 只提取 WASM 和文件系统归档，不运行 npm 安装脚本 | [上游](https://www.npmjs.com/package/@runno/sandbox/v/0.10.3) | 包内 LICENSE，MIT |
| CPython | 3.11.3 | 解释器和标准库归档 | [上游](https://github.com/python/cpython/tree/v3.11.3) | [PSF 与随附条款](Engine/notices/CPython-3.11.3.txt) |
| VMware WASI | 随 Runno 0.10.3 | Python WASI 构建来源，见 [组件脚本](xtool/component_packs.py) | [上游](https://github.com/vmware-labs/webassembly-language-runtimes) | [Apache-2.0](Engine/notices/VMware-WASI.txt) |
| QuickJS | 随 Runno 0.10.3 | JavaScript 解释器 | [上游](https://bellard.org/quickjs/) | [MIT](Engine/notices/QuickJS.txt) |
| WasmEdge QuickJS | 随 Runno 0.10.3 | wasmedge_quickjs.wasm，未另引入整套 WasmEdge 宿主 | [上游](https://github.com/second-state/wasmedge-quickjs) | [Apache-2.0](Engine/notices/WasmEdge-QuickJS.txt) |
| LLVM、Clang、LLD | 8.0.1，见 clang.wasm 与 wasm-ld.wasm 版本标识 | C/C++ 编译器、wasm-ld 和 clang-fs | [上游](https://github.com/llvm/llvm-project) | [LLVM](Engine/notices/LLVM.txt) · [Clang](Engine/notices/clang.txt) · [LLD](Engine/notices/LLD.txt)，Illinois/NCSA |
| libc++、libc++abi、compiler-rt builtins | 随 Runno 0.10.3 | clang-fs 内 C++ 标准库、ABI 和内建函数 | [上游](https://github.com/llvm/llvm-project) | [libc++](Engine/notices/libcxx.txt) · [ABI](Engine/notices/libcxxabi.txt) · [compiler-rt](https://github.com/llvm/llvm-project/tree/main/compiler-rt) |
| wasi-libc | 随 Runno 0.10.3 | C 运行库、启动对象与兼容库 | [上游](https://github.com/WebAssembly/wasi-libc) | [多许可说明](Engine/notices/wasi-libc.txt) · [Apache 与 LLVM 例外](Engine/notices/wasi-libc-ApacheLLVM.txt) · [MIT](Engine/notices/wasi-libc-MIT.txt) |
| cloudlibc | 随 wasi-libc | 底层 C 接口来源 | [上游](https://github.com/NuxiNL/cloudlibc) | [BSD-2-Clause](Engine/notices/cloudlibc.txt) |
| musl、musl-fts | 随 wasi-libc | C 库及目录遍历源码来源 | [musl](https://musl.libc.org/) · [fts](https://github.com/void-linux/musl-fts) | [musl](Engine/notices/musl.txt) · [BSD-3-Clause](Engine/notices/musl-fts.txt) |
| dlmalloc、emmalloc | 随 wasi-libc 声明 | 分配器来源，未逐项确认最终链接 | [上游](https://github.com/WebAssembly/wasi-libc) | [CC0、MIT](Engine/notices/wasi-libc.txt) |

</details>

<details>
<summary>CPython WASI 二进制中的 C 库版本线索（5 项）</summary>

以下记录来自 Runno 0.10.3 的 python-3.11.3.wasm。字符串仅作版本线索，缺少原始编译清单的项目仍待核实。

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| bzip2 | 1.0.8，构建标识 | bz2 压缩 | [上游](https://sourceware.org/bzip2/) | [COPYING](https://sourceware.org/git/?p=bzip2.git;a=blob;f=COPYING) |
| zlib | 1.2.13 字符串 | 压缩支持 | [上游](https://zlib.net/) | [许可](https://zlib.net/zlib_license.html) |
| SQLite | 3.41.2 字符串 | Python 数据库模块 | [上游](https://sqlite.org/) | [声明](https://sqlite.org/copyright.html) |
| Expat | [2.5.0](https://github.com/python/cpython/blob/v3.11.3/Modules/expat/expat.h)，与所附头文件一致 | XML 解析 | [CPython 所附源码](https://github.com/python/cpython/tree/v3.11.3/Modules/expat) | [Expat 许可](https://github.com/libexpat/libexpat/blob/master/expat/COPYING) |
| libmpdec | [2.5.1](https://github.com/python/cpython/blob/v3.11.3/Modules/_decimal/libmpdec/mpdecimal.h)，与所附头文件一致 | 十进制运算 | [CPython 所附源码](https://github.com/python/cpython/tree/v3.11.3/Modules/_decimal/libmpdec) | [上游声明](https://www.bytereef.org/mpdecimal/) |

</details>

下列版本来自已校验 WASM 的内嵌源码标识。仅统计能直接辨认的包名与版本，未把这些记录当作单独安装的模块或完整构建锁文件。

<details>
<summary>Runno 二进制内的 Rust 包版本（16 项）</summary>

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| argparse | 0.2.2 | wasmedge_quickjs.wasm 内可辨识的版本记录 | [crate](https://crates.io/crates/argparse/0.2.2) | [上游清单](https://docs.rs/crate/argparse/0.2.2/source/Cargo.toml) |
| compiler_builtins | 0.1.71 | wasmedge_quickjs.wasm 内可辨识的版本记录 | [crate](https://crates.io/crates/compiler_builtins/0.1.71) | [上游清单](https://docs.rs/crate/compiler_builtins/0.1.71/source/Cargo.toml) |
| compiler_builtins | 0.1.84 | python-3.11.3.wasm 内可辨识的版本记录 | [crate](https://crates.io/crates/compiler_builtins/0.1.84) | [上游清单](https://docs.rs/crate/compiler_builtins/0.1.84/source/Cargo.toml) |
| dlmalloc | 0.2.3 | python-3.11.3.wasm 内可辨识的版本记录 | [crate](https://crates.io/crates/dlmalloc/0.2.3) | [上游清单](https://docs.rs/crate/dlmalloc/0.2.3/source/Cargo.toml) |
| encoding | 0.2.33 | wasmedge_quickjs.wasm 内可辨识的版本记录 | [crate](https://crates.io/crates/encoding/0.2.33) | [上游清单](https://docs.rs/crate/encoding/0.2.33/source/Cargo.toml) |
| encoding-index-simpchinese | 1.20141219.5 | wasmedge_quickjs.wasm 内可辨识的版本记录 | [crate](https://crates.io/crates/encoding-index-simpchinese/1.20141219.5) | [上游清单](https://docs.rs/crate/encoding-index-simpchinese/1.20141219.5/source/Cargo.toml) |
| encoding-index-singlebyte | 1.20141219.5 | wasmedge_quickjs.wasm 内可辨识的版本记录 | [crate](https://crates.io/crates/encoding-index-singlebyte/1.20141219.5) | [上游清单](https://docs.rs/crate/encoding-index-singlebyte/1.20141219.5/source/Cargo.toml) |
| hashbrown | 0.12.0 | wasmedge_quickjs.wasm 内可辨识的版本记录 | [crate](https://crates.io/crates/hashbrown/0.12.0) | [上游清单](https://docs.rs/crate/hashbrown/0.12.0/source/Cargo.toml) |
| hashbrown | 0.12.3 | python-3.11.3.wasm 内可辨识的版本记录 | [crate](https://crates.io/crates/hashbrown/0.12.3) | [上游清单](https://docs.rs/crate/hashbrown/0.12.3/source/Cargo.toml) |
| idna | 0.3.0 | wasmedge_quickjs.wasm 内可辨识的版本记录 | [crate](https://crates.io/crates/idna/0.3.0) | [上游清单](https://docs.rs/crate/idna/0.3.0/source/Cargo.toml) |
| percent-encoding | 2.2.0 | wasmedge_quickjs.wasm 内可辨识的版本记录 | [crate](https://crates.io/crates/percent-encoding/2.2.0) | [上游清单](https://docs.rs/crate/percent-encoding/2.2.0/source/Cargo.toml) |
| rustc-demangle | 0.1.21 | wasmedge_quickjs.wasm、python-3.11.3.wasm 内可辨识的版本记录 | [crate](https://crates.io/crates/rustc-demangle/0.1.21) | [上游清单](https://docs.rs/crate/rustc-demangle/0.1.21/source/Cargo.toml) |
| tinyvec | 1.6.0 | wasmedge_quickjs.wasm 内可辨识的版本记录 | [crate](https://crates.io/crates/tinyvec/1.6.0) | [上游清单](https://docs.rs/crate/tinyvec/1.6.0/source/Cargo.toml) |
| unicode-normalization | 0.1.21 | wasmedge_quickjs.wasm 内可辨识的版本记录 | [crate](https://crates.io/crates/unicode-normalization/0.1.21) | [上游清单](https://docs.rs/crate/unicode-normalization/0.1.21/source/Cargo.toml) |
| url | 2.3.1 | wasmedge_quickjs.wasm 内可辨识的版本记录 | [crate](https://crates.io/crates/url/2.3.1) | [上游清单](https://docs.rs/crate/url/2.3.1/source/Cargo.toml) |
| wasi | 0.11.0+wasi-snapshot-preview1 | wasmedge_quickjs.wasm 内可辨识的版本记录 | [crate](https://crates.io/crates/wasi/0.11.0+wasi-snapshot-preview1) | [上游清单](https://docs.rs/crate/wasi/0.11.0+wasi-snapshot-preview1/source/Cargo.toml) |

</details>

### 前端预览

[前端资源脚本](ci/frontend.py) 从 4 个校验过的 npm 包提取 5 个模块，SFC 增加 [本地入口](ci/frontend-sfc.js)。[全量](Engine/frontend_embedded_full.go) 直接嵌入，[Lite](Engine/frontend_embedded_lite.go) 不嵌入。内部模块按浏览器构建中的代码及 [Vue v3.5.13 锁文件](https://github.com/vuejs/core/blob/v3.5.13/pnpm-lock.yaml) 核对，版本来自对应依赖边。未沿用完整 npm 开发依赖树。

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| react | 18.3.1 | react.js 和 jsx.js | [上游](https://www.npmjs.com/package/react/v/18.3.1) | MIT，包内 LICENSE |
| react-dom | 18.3.1 | dom.js，UMD 渲染器 | [上游](https://www.npmjs.com/package/react-dom/v/18.3.1) | MIT，包内 LICENSE |
| scheduler | 依赖范围 ^0.23.2 | React UMD 共享调度代码，未单独安装 | [上游](https://github.com/facebook/react/tree/v18.3.1/packages/scheduler) | [React LICENSE](https://github.com/facebook/react/blob/v18.3.1/LICENSE) |
| vue | 3.5.13 | vue.js，浏览器运行时 | [上游](https://www.npmjs.com/package/vue/v/3.5.13) | MIT，包内 LICENSE |
| @vue/compiler-sfc | 3.5.13 | compiler.js，单文件组件解析和编译 | [上游](https://www.npmjs.com/package/@vue/compiler-sfc/v/3.5.13) | MIT，包内 LICENSE |
| @vue/runtime-dom、@vue/runtime-core、@vue/reactivity、@vue/shared | 3.5.13 | Vue 运行时与共享代码 | [上游](https://github.com/vuejs/core/tree/v3.5.13/packages) | [MIT](https://github.com/vuejs/core/blob/v3.5.13/LICENSE) |
| @vue/compiler-core、@vue/compiler-dom、@vue/compiler-ssr | 3.5.13 | SFC 所用编译器模块，未单独装载服务端渲染器 | [上游](https://github.com/vuejs/core/tree/v3.5.13/packages) | [MIT](https://github.com/vuejs/core/blob/v3.5.13/LICENSE) |

<details>
<summary>SFC 浏览器构建内部依赖（16 项）</summary>

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| @babel/parser | 7.25.3 | 脚本解析 | [npm](https://www.npmjs.com/package/@babel/parser/v/7.25.3) | [MIT](https://registry.npmjs.org/@babel/parser/7.25.3) |
| entities | 4.5.0 | HTML实体解码 | [npm](https://www.npmjs.com/package/entities/v/4.5.0) | [BSD-2-Clause](https://registry.npmjs.org/entities/4.5.0) |
| estree-walker | 2.0.2 | 语法树遍历 | [npm](https://www.npmjs.com/package/estree-walker/v/2.0.2) | [MIT](https://registry.npmjs.org/estree-walker/2.0.2) |
| magic-string | 0.30.11 | 源码编辑 | [npm](https://www.npmjs.com/package/magic-string/v/0.30.11) | [MIT](https://registry.npmjs.org/magic-string/0.30.11) |
| @jridgewell/sourcemap-codec | 1.5.0 | 映射编解码 | [npm](https://www.npmjs.com/package/@jridgewell/sourcemap-codec/v/1.5.0) | [MIT](https://registry.npmjs.org/@jridgewell/sourcemap-codec/1.5.0) |
| source-map-js | 1.2.0 | SFC源码映射 | [npm](https://www.npmjs.com/package/source-map-js/v/1.2.0) | [BSD-3-Clause](https://registry.npmjs.org/source-map-js/1.2.0) |
| source-map-js | 1.2.1 | PostCSS源码映射 | [npm](https://www.npmjs.com/package/source-map-js/v/1.2.1) | [BSD-3-Clause](https://registry.npmjs.org/source-map-js/1.2.1) |
| postcss | 8.4.48 | 样式转换 | [npm](https://www.npmjs.com/package/postcss/v/8.4.48) | [MIT](https://registry.npmjs.org/postcss/8.4.48) |
| nanoid | 3.3.7 | PostCSS输入标识 | [npm](https://www.npmjs.com/package/nanoid/v/3.3.7) | [MIT](https://registry.npmjs.org/nanoid/3.3.7) |
| picocolors | 1.1.1 | 诊断着色 | [npm](https://www.npmjs.com/package/picocolors/v/1.1.1) | [ISC](https://registry.npmjs.org/picocolors/1.1.1) |
| postcss-selector-parser | 7.0.0 | 样式选择器 | [npm](https://www.npmjs.com/package/postcss-selector-parser/v/7.0.0) | [MIT](https://registry.npmjs.org/postcss-selector-parser/7.0.0) |
| cssesc | 3.0.0 | CSS转义 | [npm](https://www.npmjs.com/package/cssesc/v/3.0.0) | [MIT](https://registry.npmjs.org/cssesc/3.0.0) |
| util-deprecate | 1.0.2 | 选择器库依赖 | [npm](https://www.npmjs.com/package/util-deprecate/v/1.0.2) | [MIT](https://registry.npmjs.org/util-deprecate/1.0.2) |
| hash-sum | 2.0.0 | 样式变量哈希 | [npm](https://www.npmjs.com/package/hash-sum/v/2.0.0) | [MIT](https://registry.npmjs.org/hash-sum/2.0.0) |
| merge-source-map | 1.1.0 | 合并映射 | [npm](https://www.npmjs.com/package/merge-source-map/v/1.1.0) | [MIT](https://registry.npmjs.org/merge-source-map/1.1.0) |
| source-map | 0.6.1 | 合并器依赖 | [npm](https://www.npmjs.com/package/source-map/v/0.6.1) | [BSD-3-Clause](https://registry.npmjs.org/source-map/0.6.1) |

</details>

## 终端和基础系统

非 Lite 的 [xtool ARM64 脚本](xtool/arm64.py) 只编译解释器和兼容层的指定源码，应用 [本地补丁](xtool/linux)。上游的图形栈、其他终端界面、JIT 和 Alpine 镜像不在此引入范围。

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| LinuxRunner | f97a5264a55344002222c26d5fa8732aac3c6f6c | ARM64 指令解释、内核兼容层、文件系统和 vDSO，静态编入 runner.a | [上游](https://github.com/mxhm11cr/LinuxRunner/tree/f97a5264a55344002222c26d5fa8732aac3c6f6c) | [GPLv3 与上游贡献条款](https://github.com/mxhm11cr/LinuxRunner/blob/f97a5264a55344002222c26d5fa8732aac3c6f6c/THIRD_PARTY_NOTICES.md) · [LICENSE.IOS](https://github.com/mxhm11cr/LinuxRunner/blob/f97a5264a55344002222c26d5fa8732aac3c6f6c/LICENSE.IOS) |
| ios-linuxkit | abe413540d4ff8b4ad6b52447ab80f824c58495f | LinuxRunner 直接上游，继承源码 | [上游](https://github.com/rcarmo/ios-linuxkit) | [SOURCE_ORIGIN.txt](https://github.com/mxhm11cr/LinuxRunner/blob/f97a5264a55344002222c26d5fa8732aac3c6f6c/SOURCE_ORIGIN.txt) |
| iSH | 经上述 ios-linuxkit 基线，未单列更早修订 | 解释器和文件系统历史来源 | [上游](https://github.com/ish-app/ish) | [LinuxRunner 许可记录](https://github.com/mxhm11cr/LinuxRunner/blob/f97a5264a55344002222c26d5fa8732aac3c6f6c/LICENSE.md) |
| Debian / debuerreotype | 13 trixie-slim arm64 · c6456e3451089a15330de6fa33c75d47fa1ef247 | OCI 根文件系统转换为 Debian.gz 和文件元数据 | [上游](https://github.com/debuerreotype/docker-debian-artifacts/tree/c6456e3451089a15330de6fa33c75d47fa1ef247/trixie/slim/oci) | [Debian 版权资料](https://www.debian.org/legal/licenses/) 与下表各包声明 |

固定层 SHA-256 为 `9ecb652be573c707bd41b8b97f2597c2edd52a5ca421b966f5c8fc8a118ba6ed`。以下逐项读取层内 `var/lib/dpkg/status` 的已安装记录，随包副本为 `debian-packages.txt`。版本列显示二进制包版本，括号内为有差异的源码版本。源码链接按 Source 字段回溯。许可路径相对客户系统的 `/usr/share/doc/`，公用文本在 `/usr/share/common-licenses/`。不含用户后来安装的包。

<details>
<summary>Debian 基础镜像的已安装软件包（78 项）</summary>

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| apt | 3.0.4 | 基础镜像 · admin · arm64 | [apt](https://snapshot.debian.org/package/apt/3.0.4/) | `apt/copyright` |
| base-files | 13.8+deb13u8 | 基础镜像 · admin · arm64 | [base-files](https://snapshot.debian.org/package/base-files/13.8+deb13u8/) | `base-files/copyright` |
| base-passwd | 3.6.7 | 基础镜像 · admin · arm64 | [base-passwd](https://snapshot.debian.org/package/base-passwd/3.6.7/) | `base-passwd/copyright` |
| bash | 5.2.37-2+b10（源码 5.2.37-2） | 基础镜像 · shells · arm64 | [bash](https://snapshot.debian.org/package/bash/5.2.37-2/) | `bash/copyright` |
| bsdutils | 1:2.41.5-0+deb13u1（源码 2.41.5-0+deb13u1） | 基础镜像 · utils · arm64 | [util-linux](https://snapshot.debian.org/package/util-linux/2.41.5-0+deb13u1/) | `bsdutils/copyright` |
| coreutils | 9.7-3 | 基础镜像 · utils · arm64 | [coreutils](https://snapshot.debian.org/package/coreutils/9.7-3/) | `coreutils/copyright` |
| dash | 0.5.12-12 | 基础镜像 · shells · arm64 | [dash](https://snapshot.debian.org/package/dash/0.5.12-12/) | `dash/copyright` |
| debconf | 1.5.91 | 基础镜像 · admin · all | [debconf](https://snapshot.debian.org/package/debconf/1.5.91/) | `debconf/copyright` |
| debian-archive-keyring | 2025.1 | 基础镜像 · misc · all | [debian-archive-keyring](https://snapshot.debian.org/package/debian-archive-keyring/2025.1/) | `debian-archive-keyring/copyright` |
| debianutils | 5.23.2 | 基础镜像 · utils · arm64 | [debianutils](https://snapshot.debian.org/package/debianutils/5.23.2/) | `debianutils/copyright` |
| diffutils | 1:3.10-4 | 基础镜像 · utils · arm64 | [diffutils](https://snapshot.debian.org/package/diffutils/1:3.10-4/) | `diffutils/copyright` |
| dpkg | 1.22.22 | 基础镜像 · admin · arm64 | [dpkg](https://snapshot.debian.org/package/dpkg/1.22.22/) | `dpkg/copyright` |
| findutils | 4.10.0-3 | 基础镜像 · utils · arm64 | [findutils](https://snapshot.debian.org/package/findutils/4.10.0-3/) | `findutils/copyright` |
| gcc-14-base | 14.2.0-19 | 基础镜像 · libs · arm64 | [gcc-14](https://snapshot.debian.org/package/gcc-14/14.2.0-19/) | `gcc-14-base/copyright` |
| grep | 3.11-4+b1（源码 3.11-4） | 基础镜像 · utils · arm64 | [grep](https://snapshot.debian.org/package/grep/3.11-4/) | `grep/copyright` |
| gzip | 1.13-1+deb13u1 | 基础镜像 · utils · arm64 | [gzip](https://snapshot.debian.org/package/gzip/1.13-1+deb13u1/) | `gzip/copyright` |
| hostname | 3.25 | 基础镜像 · admin · arm64 | [hostname](https://snapshot.debian.org/package/hostname/3.25/) | `hostname/copyright` |
| init-system-helpers | 1.69~deb13u1 | 基础镜像 · admin · all | [init-system-helpers](https://snapshot.debian.org/package/init-system-helpers/1.69~deb13u1/) | `init-system-helpers/copyright` |
| libacl1 | 2.3.2-2+b1（源码 2.3.2-2） | 基础镜像 · libs · arm64 | [acl](https://snapshot.debian.org/package/acl/2.3.2-2/) | `libacl1/copyright` |
| libapt-pkg7.0 | 3.0.4 | 基础镜像 · libs · arm64 | [apt](https://snapshot.debian.org/package/apt/3.0.4/) | `libapt-pkg7.0/copyright` |
| libattr1 | 1:2.5.2-3 | 基础镜像 · libs · arm64 | [attr](https://snapshot.debian.org/package/attr/1:2.5.2-3/) | `libattr1/copyright` |
| libaudit-common | 1:4.0.2-2+deb13u1 | 基础镜像 · libs · all | [audit](https://snapshot.debian.org/package/audit/1:4.0.2-2+deb13u1/) | `libaudit-common/copyright` |
| libaudit1 | 1:4.0.2-2+deb13u1 | 基础镜像 · libs · arm64 | [audit](https://snapshot.debian.org/package/audit/1:4.0.2-2+deb13u1/) | `libaudit1/copyright` |
| libblkid1 | 2.41.5-0+deb13u1 | 基础镜像 · libs · arm64 | [util-linux](https://snapshot.debian.org/package/util-linux/2.41.5-0+deb13u1/) | `libblkid1/copyright` |
| libbsd0 | 0.12.2-2 | 基础镜像 · libs · arm64 | [libbsd](https://snapshot.debian.org/package/libbsd/0.12.2-2/) | `libbsd0/copyright` |
| libbz2-1.0 | 1.0.8-6 | 基础镜像 · libs · arm64 | [bzip2](https://snapshot.debian.org/package/bzip2/1.0.8-6/) | `libbz2-1.0/copyright` |
| libc-bin | 2.41-12+deb13u6 | 基础镜像 · libs · arm64 | [glibc](https://snapshot.debian.org/package/glibc/2.41-12+deb13u6/) | `libc-bin/copyright` |
| libc6 | 2.41-12+deb13u6 | 基础镜像 · libs · arm64 | [glibc](https://snapshot.debian.org/package/glibc/2.41-12+deb13u6/) | `libc6/copyright` |
| libcap-ng0 | 0.8.5-4+b1（源码 0.8.5-4） | 基础镜像 · libs · arm64 | [libcap-ng](https://snapshot.debian.org/package/libcap-ng/0.8.5-4/) | `libcap-ng0/copyright` |
| libcap2 | 1:2.75-10+deb13u1+b3（源码 1:2.75-10+deb13u1） | 基础镜像 · libs · arm64 | [libcap2](https://snapshot.debian.org/package/libcap2/1:2.75-10+deb13u1/) | `libcap2/copyright` |
| libcrypt1 | 1:4.4.38-1 | 基础镜像 · libs · arm64 | [libxcrypt](https://snapshot.debian.org/package/libxcrypt/1:4.4.38-1/) | `libcrypt1/copyright` |
| libdb5.3t64 | 5.3.28+dfsg2-9 | 基础镜像 · libs · arm64 | [db5.3](https://snapshot.debian.org/package/db5.3/5.3.28+dfsg2-9/) | `libdb5.3t64/copyright` |
| libdebconfclient0 | 0.280 | 基础镜像 · libs · arm64 | [cdebconf](https://snapshot.debian.org/package/cdebconf/0.280/) | `libdebconfclient0/copyright` |
| libgcc-s1 | 14.2.0-19 | 基础镜像 · libs · arm64 | [gcc-14](https://snapshot.debian.org/package/gcc-14/14.2.0-19/) | `gcc-14-base/copyright` |
| libgmp10 | 2:6.3.0+dfsg-3 | 基础镜像 · libs · arm64 | [gmp](https://snapshot.debian.org/package/gmp/2:6.3.0+dfsg-3/) | `libgmp10/copyright` |
| libhogweed6t64 | 3.10.1-1 | 基础镜像 · libs · arm64 | [nettle](https://snapshot.debian.org/package/nettle/3.10.1-1/) | `libhogweed6t64/copyright` |
| liblastlog2-2 | 2.41.5-0+deb13u1 | 基础镜像 · libs · arm64 | [util-linux](https://snapshot.debian.org/package/util-linux/2.41.5-0+deb13u1/) | `liblastlog2-2/copyright` |
| liblz4-1 | 1.10.0-4 | 基础镜像 · libs · arm64 | [lz4](https://snapshot.debian.org/package/lz4/1.10.0-4/) | `liblz4-1/copyright` |
| liblzma5 | 5.8.1-1+deb13u2 | 基础镜像 · libs · arm64 | [xz-utils](https://snapshot.debian.org/package/xz-utils/5.8.1-1+deb13u2/) | `liblzma5/copyright` |
| libmd0 | 1.1.0-2+b1（源码 1.1.0-2） | 基础镜像 · libs · arm64 | [libmd](https://snapshot.debian.org/package/libmd/1.1.0-2/) | `libmd0/copyright` |
| libmount1 | 2.41.5-0+deb13u1 | 基础镜像 · libs · arm64 | [util-linux](https://snapshot.debian.org/package/util-linux/2.41.5-0+deb13u1/) | `libmount1/copyright` |
| libnettle8t64 | 3.10.1-1 | 基础镜像 · libs · arm64 | [nettle](https://snapshot.debian.org/package/nettle/3.10.1-1/) | `libnettle8t64/copyright` |
| libpam-modules | 1.7.0-5 | 基础镜像 · admin · arm64 | [pam](https://snapshot.debian.org/package/pam/1.7.0-5/) | `libpam-modules/copyright` |
| libpam-modules-bin | 1.7.0-5 | 基础镜像 · admin · arm64 | [pam](https://snapshot.debian.org/package/pam/1.7.0-5/) | `libpam-modules-bin/copyright` |
| libpam-runtime | 1.7.0-5 | 基础镜像 · admin · all | [pam](https://snapshot.debian.org/package/pam/1.7.0-5/) | `libpam-runtime/copyright` |
| libpam0g | 1.7.0-5 | 基础镜像 · libs · arm64 | [pam](https://snapshot.debian.org/package/pam/1.7.0-5/) | `libpam0g/copyright` |
| libpcre2-8-0 | 10.46-1~deb13u3 | 基础镜像 · libs · arm64 | [pcre2](https://snapshot.debian.org/package/pcre2/10.46-1~deb13u3/) | `libpcre2-8-0/copyright` |
| libseccomp2 | 2.6.0-2 | 基础镜像 · libs · arm64 | [libseccomp](https://snapshot.debian.org/package/libseccomp/2.6.0-2/) | `libseccomp2/copyright` |
| libselinux1 | 3.8.1-1 | 基础镜像 · libs · arm64 | [libselinux](https://snapshot.debian.org/package/libselinux/3.8.1-1/) | `libselinux1/copyright` |
| libsemanage-common | 3.8.1-1 | 基础镜像 · libs · all | [libsemanage](https://snapshot.debian.org/package/libsemanage/3.8.1-1/) | `libsemanage-common/copyright` |
| libsemanage2 | 3.8.1-1 | 基础镜像 · libs · arm64 | [libsemanage](https://snapshot.debian.org/package/libsemanage/3.8.1-1/) | `libsemanage2/copyright` |
| libsepol2 | 3.8.1-1 | 基础镜像 · libs · arm64 | [libsepol](https://snapshot.debian.org/package/libsepol/3.8.1-1/) | `libsepol2/copyright` |
| libsmartcols1 | 2.41.5-0+deb13u1 | 基础镜像 · libs · arm64 | [util-linux](https://snapshot.debian.org/package/util-linux/2.41.5-0+deb13u1/) | `libsmartcols1/copyright` |
| libsqlite3-0 | 3.46.1-7+deb13u2 | 基础镜像 · libs · arm64 | [sqlite3](https://snapshot.debian.org/package/sqlite3/3.46.1-7+deb13u2/) | `libsqlite3-0/copyright` |
| libssl3t64 | 3.5.10-1~deb13u1 | 基础镜像 · libs · arm64 | [openssl](https://snapshot.debian.org/package/openssl/3.5.10-1~deb13u1/) | `libssl3t64/copyright` |
| libstdc++6 | 14.2.0-19 | 基础镜像 · libs · arm64 | [gcc-14](https://snapshot.debian.org/package/gcc-14/14.2.0-19/) | `gcc-14-base/copyright` |
| libsystemd0 | 257.13-1~deb13u1 | 基础镜像 · libs · arm64 | [systemd](https://snapshot.debian.org/package/systemd/257.13-1~deb13u1/) | `libsystemd0/copyright` |
| libtinfo6 | 6.5+20250216-2 | 基础镜像 · libs · arm64 | [ncurses](https://snapshot.debian.org/package/ncurses/6.5+20250216-2/) | `libtinfo6/copyright` |
| libudev1 | 257.13-1~deb13u1 | 基础镜像 · libs · arm64 | [systemd](https://snapshot.debian.org/package/systemd/257.13-1~deb13u1/) | `libudev1/copyright` |
| libuuid1 | 2.41.5-0+deb13u1 | 基础镜像 · libs · arm64 | [util-linux](https://snapshot.debian.org/package/util-linux/2.41.5-0+deb13u1/) | `libuuid1/copyright` |
| libxxhash0 | 0.8.3-2 | 基础镜像 · libs · arm64 | [xxhash](https://snapshot.debian.org/package/xxhash/0.8.3-2/) | `libxxhash0/copyright` |
| libzstd1 | 1.5.7+dfsg-1+deb13u1 | 基础镜像 · libs · arm64 | [libzstd](https://snapshot.debian.org/package/libzstd/1.5.7+dfsg-1+deb13u1/) | `libzstd1/copyright` |
| login | 1:4.16.0-2+really2.41.5-0+deb13u1（源码 2.41.5-0+deb13u1） | 基础镜像 · admin · arm64 | [util-linux](https://snapshot.debian.org/package/util-linux/2.41.5-0+deb13u1/) | `login/copyright` |
| login.defs | 1:4.17.5-0+deb13u1 | 基础镜像 · admin · all | [shadow](https://snapshot.debian.org/package/shadow/1:4.17.5-0+deb13u1/) | `login.defs/copyright` |
| mawk | 1.3.4.20250131-1 | 基础镜像 · interpreters · arm64 | [mawk](https://snapshot.debian.org/package/mawk/1.3.4.20250131-1/) | `mawk/copyright` |
| mount | 2.41.5-0+deb13u1 | 基础镜像 · admin · arm64 | [util-linux](https://snapshot.debian.org/package/util-linux/2.41.5-0+deb13u1/) | `mount/copyright` |
| ncurses-base | 6.5+20250216-2 | 基础镜像 · misc · all | [ncurses](https://snapshot.debian.org/package/ncurses/6.5+20250216-2/) | `ncurses-base/copyright` |
| ncurses-bin | 6.5+20250216-2 | 基础镜像 · utils · arm64 | [ncurses](https://snapshot.debian.org/package/ncurses/6.5+20250216-2/) | `ncurses-bin/copyright` |
| openssl-provider-legacy | 3.5.10-1~deb13u1 | 基础镜像 · utils · arm64 | [openssl](https://snapshot.debian.org/package/openssl/3.5.10-1~deb13u1/) | `openssl-provider-legacy/copyright` |
| passwd | 1:4.17.5-0+deb13u1 | 基础镜像 · admin · arm64 | [shadow](https://snapshot.debian.org/package/shadow/1:4.17.5-0+deb13u1/) | `passwd/copyright` |
| perl-base | 5.40.1-6+deb13u1 | 基础镜像 · perl · arm64 | [perl](https://snapshot.debian.org/package/perl/5.40.1-6+deb13u1/) | `perl-base/copyright` |
| sed | 4.9-2+deb13u1 | 基础镜像 · utils · arm64 | [sed](https://snapshot.debian.org/package/sed/4.9-2+deb13u1/) | `sed/copyright` |
| sqv | 1.3.0-3+b2（源码 1.3.0-3） | 基础镜像 · utils · arm64 | [rust-sequoia-sqv](https://snapshot.debian.org/package/rust-sequoia-sqv/1.3.0-3/) | `sqv/copyright` |
| sysvinit-utils | 3.14-4 | 基础镜像 · admin · arm64 | [sysvinit](https://snapshot.debian.org/package/sysvinit/3.14-4/) | `sysvinit-utils/copyright` |
| tar | 1.35+dfsg-3.1 | 基础镜像 · utils · arm64 | [tar](https://snapshot.debian.org/package/tar/1.35+dfsg-3.1/) | `tar/copyright` |
| tzdata | 2026f-0+deb13u1 | 基础镜像 · localization · all | [tzdata](https://snapshot.debian.org/package/tzdata/2026f-0+deb13u1/) | `tzdata/copyright` |
| util-linux | 2.41.5-0+deb13u1 | 基础镜像 · utils · arm64 | [util-linux](https://snapshot.debian.org/package/util-linux/2.41.5-0+deb13u1/) | `util-linux/copyright` |
| zlib1g | 1:1.3.dfsg+really1.3.1-1+deb13u1 | 基础镜像 · libs · arm64 | [zlib](https://snapshot.debian.org/package/zlib/1:1.3.dfsg+really1.3.1-1+deb13u1/) | `zlib1g/copyright` |

</details>

## 可选组件和按需资源

### 语言工具链与组件包

[资源准备脚本](ci/extra-languages.py) 会为构建和测试准备归档。[应用下载清单](Sources/SaugerCore/Toolchains.swift) 和 [安装白名单](Engine/install.go) 控制按需安装，实际链接参数见 [语言运行入口](Engine/extra.go)。未提取 JavaScript 加载器、browser_wasi_shim 或 memfs。

<details>
<summary>按需语言工具链（10 项）</summary>

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| @live-codes/swift-wasm | 0.1.0 | Swift 前端、wasm-ld 和核心 sysroot | [上游](https://www.npmjs.com/package/@live-codes/swift-wasm/v/0.1.0) | 包内 LICENSE 为 MIT，工具链见 THIRD-PARTY-NOTICES.md |
| swift-toolchain-wasm | swift-6.3.3-wasm | Swift 编译器、标准库、LLVM、Clang、LLD、compiler-rt、libc++、libc++abi、wasi-libc | [上游](https://github.com/tothambrus11/swift-toolchain-wasm/releases/tag/swift-6.3.3-wasm) | [包内声明](https://unpkg.com/@live-codes/swift-wasm@0.1.0/THIRD-PARTY-NOTICES.md)，Swift 和 LLVM 各含例外 |
| Swift CoreFoundation、Testing、libxml2 | 随 swift-6.3.3-wasm | sysroot 另含这些静态库，未证实每个用户程序均链接 | [Swift](https://github.com/swiftlang/swift-corelibs-foundation) · [Testing](https://github.com/swiftlang/swift-testing) · [libxml2](https://gitlab.gnome.org/GNOME/libxml2) | 各自上游许可，归档未逐项给出独立修订 |
| @live-codes/clang-wasm | 0.3.0 | Objective-C 与 Objective-C++ 的编译器、链接器、sysroot、头文件和 libobjc.a | [上游](https://www.npmjs.com/package/@live-codes/clang-wasm/v/0.3.0) | 包自身 MIT，[资产声明](https://unpkg.com/@live-codes/clang-wasm@0.3.0/THIRD-PARTY-NOTICES.md) |
| Clang、LLD | 22.1.8 · ca7933e47d3a3451d81e72ac174dcb5aa28b59d1 | Objective-C 工具链的 WASM 二进制 | [上游](https://github.com/llvm/llvm-project/tree/ca7933e47d3a3451d81e72ac174dcb5aa28b59d1) | Apache-2.0 WITH LLVM-exception，见资产声明 |
| libc++、wasi-libc | 头文件 llvmorg-22.1.0、WASI SDK 33.0 | Objective-C sysroot，另含 libc++abi 与 compiler-rt builtins | [LLVM](https://github.com/llvm/llvm-project/tree/llvmorg-22.1.0) · [WASI SDK](https://github.com/WebAssembly/wasi-sdk) | 资产声明及 [wasi-libc 多许可](Engine/notices/wasi-libc.txt) |
| GNUstep libobjc2 | 随 clang-wasm 0.3.0 | Objective-C 运行库和头文件 | [上游](https://github.com/gnustep/libobjc2) | MIT，见资产声明 |
| @live-codes/wasm-rustc | 0.1.0 | Rust 编译解释和支持库归档 | [上游](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | npm 包标注 MIT，未附完整依赖许可表 |
| Rust、Miri | miri.opt.1718474653.wasm，含 1.78.0-dev 字符串 | 解释运行 Rust，未从字符串推断提交号 | [Rust](https://github.com/rust-lang/rust) · [Miri](https://github.com/rust-lang/miri) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES) · [Miri 许可](https://github.com/rust-lang/miri) |
| Rust sysroot | 随 wasm-rustc 0.1.0 | 提取 lib/rustlib 中的 .rlib 和 .so，详见下表 | [上游](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | 逐库版本和条款以原始构建材料为准 |

</details>

<details>
<summary>Rust 解释器的库文件，文件名标识不代表版本号（27 项）</summary>

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| addr2line | 0.1.0 包内标识 `b8754aeb03c02354` | Rust sysroot · .rlib | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |
| adler | 0.1.0 包内标识 `05c3545f6cd12159` | Rust sysroot · .rlib | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |
| alloc | 0.1.0 包内标识 `0dab879bc41cd6bd` | Rust sysroot · .rlib | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |
| cfg_if | 0.1.0 包内标识 `c7fd2cef50341546` | Rust sysroot · .rlib | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |
| compiler_builtins | 0.1.0 包内标识 `a99947d020d809d6` | Rust sysroot · .rlib | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |
| core | 0.1.0 包内标识 `4b8e8a815d049db3` | Rust sysroot · .rlib | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |
| getopts | 0.1.0 包内标识 `bbb75529e85d129d` | Rust sysroot · .rlib | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |
| gimli | 0.1.0 包内标识 `598847d27d7a3cbf` | Rust sysroot · .rlib | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |
| hashbrown | 0.1.0 包内标识 `d2ff91fdf93cacb2` | Rust sysroot · .rlib | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |
| libc | 0.1.0 包内标识 `dc63949c664c3fce` | Rust sysroot · .rlib | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |
| memchr | 0.1.0 包内标识 `2d3a423be1a6cb96` | Rust sysroot · .rlib | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |
| miniz_oxide | 0.1.0 包内标识 `b109506a0ccc4c6a` | Rust sysroot · .rlib | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |
| object | 0.1.0 包内标识 `7b48def7544c748b` | Rust sysroot · .rlib | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |
| panic_abort | 0.1.0 包内标识 `c93441899b93b849` | Rust sysroot · .rlib | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |
| panic_unwind | 0.1.0 包内标识 `11d9ba05b60bf694` | Rust sysroot · .rlib | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |
| proc_macro | 0.1.0 包内标识 `1a7f7840bb9983dc` | Rust sysroot · .rlib | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |
| rustc_demangle | 0.1.0 包内标识 `59342a335246393d` | Rust sysroot · .rlib | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |
| rustc_std_workspace_alloc | 0.1.0 包内标识 `552b185085090ff6` | Rust sysroot · .rlib | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |
| rustc_std_workspace_core | 0.1.0 包内标识 `5d8a121daa7eeaa9` | Rust sysroot · .rlib | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |
| rustc_std_workspace_std | 0.1.0 包内标识 `97f43841ce452f7d` | Rust sysroot · .rlib | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |
| std_detect | 0.1.0 包内标识 `cca21eebc4281add` | Rust sysroot · .rlib | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |
| std | 0.1.0 包内标识 `bdedb7706a556da2` | Rust sysroot · .rlib | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |
| sysroot | 0.1.0 包内标识 `f654e185be3ffebd` | Rust sysroot · .rlib | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |
| test | 0.1.0 包内标识 `f06fa3fbc201c558` | Rust sysroot · .rlib | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |
| unicode_width | 0.1.0 包内标识 `19a0dcd589fa0877` | Rust sysroot · .rlib | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |
| unwind | 0.1.0 包内标识 `747b693f90af9445` | Rust sysroot · .rlib | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |
| std | 0.1.0 包内标识 `bdedb7706a556da2` | Rust sysroot · .so | [固定包](https://www.npmjs.com/package/@live-codes/wasm-rustc/v/0.1.0) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/main/LICENSES)，独立许可待核 |

</details>

以下从校验过的 Miri 和 Rust 支持库中提取可辨认的包名及版本，按名称和版本合并，未确认每个模块都在运行时调用。

<details>
<summary>Miri 与 sysroot 可识别的依赖（101 项）</summary>

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| addr2line | 0.21.0 | Rust sysroot 内可辨识的版本记录 | [crate](https://crates.io/crates/addr2line/0.21.0) | [上游清单](https://docs.rs/crate/addr2line/0.21.0/source/Cargo.toml) |
| adler | 1.0.2 | Rust sysroot 内可辨识的版本记录 | [crate](https://crates.io/crates/adler/1.0.2) | [上游清单](https://docs.rs/crate/adler/1.0.2/source/Cargo.toml) |
| aes | 0.8.4 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/aes/0.8.4) | [上游清单](https://docs.rs/crate/aes/0.8.4/source/Cargo.toml) |
| aho-corasick | 1.1.2 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/aho-corasick/1.1.2) | [上游清单](https://docs.rs/crate/aho-corasick/1.1.2/source/Cargo.toml) |
| annotate-snippets | 0.10.1 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/annotate-snippets/0.10.1) | [上游清单](https://docs.rs/crate/annotate-snippets/0.10.1/source/Cargo.toml) |
| anstyle | 1.0.6 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/anstyle/1.0.6) | [上游清单](https://docs.rs/crate/anstyle/1.0.6/source/Cargo.toml) |
| anyhow | 1.0.79 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/anyhow/1.0.79) | [上游清单](https://docs.rs/crate/anyhow/1.0.79/source/Cargo.toml) |
| ar_archive_writer | 0.1.5 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/ar_archive_writer/0.1.5) | [上游清单](https://docs.rs/crate/ar_archive_writer/0.1.5/source/Cargo.toml) |
| arrayvec | 0.7.4 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/arrayvec/0.7.4) | [上游清单](https://docs.rs/crate/arrayvec/0.7.4/source/Cargo.toml) |
| block-buffer | 0.10.4 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/block-buffer/0.10.4) | [上游清单](https://docs.rs/crate/block-buffer/0.10.4/source/Cargo.toml) |
| bumpalo | 3.14.0 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/bumpalo/3.14.0) | [上游清单](https://docs.rs/crate/bumpalo/3.14.0/source/Cargo.toml) |
| byteorder | 1.5.0 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/byteorder/1.5.0) | [上游清单](https://docs.rs/crate/byteorder/1.5.0/source/Cargo.toml) |
| cfg-if | 1.0.0 | Rust sysroot 内可辨识的版本记录 | [crate](https://crates.io/crates/cfg-if/1.0.0) | [上游清单](https://docs.rs/crate/cfg-if/1.0.0/source/Cargo.toml) |
| compiler_builtins | 0.1.108 | Rust sysroot 内可辨识的版本记录 | [crate](https://crates.io/crates/compiler_builtins/0.1.108) | [上游清单](https://docs.rs/crate/compiler_builtins/0.1.108/source/Cargo.toml) |
| cranelift-bforest | 0.104.1 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/cranelift-bforest/0.104.1) | [上游清单](https://docs.rs/crate/cranelift-bforest/0.104.1/source/Cargo.toml) |
| cranelift-codegen | 0.104.1 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/cranelift-codegen/0.104.1) | [上游清单](https://docs.rs/crate/cranelift-codegen/0.104.1/source/Cargo.toml) |
| cranelift-entity | 0.104.1 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/cranelift-entity/0.104.1) | [上游清单](https://docs.rs/crate/cranelift-entity/0.104.1/source/Cargo.toml) |
| cranelift-frontend | 0.104.1 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/cranelift-frontend/0.104.1) | [上游清单](https://docs.rs/crate/cranelift-frontend/0.104.1/source/Cargo.toml) |
| cranelift-module | 0.104.1 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/cranelift-module/0.104.1) | [上游清单](https://docs.rs/crate/cranelift-module/0.104.1/source/Cargo.toml) |
| cranelift-object | 0.104.1 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/cranelift-object/0.104.1) | [上游清单](https://docs.rs/crate/cranelift-object/0.104.1/source/Cargo.toml) |
| crossbeam-epoch | 0.9.18 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/crossbeam-epoch/0.9.18) | [上游清单](https://docs.rs/crate/crossbeam-epoch/0.9.18/source/Cargo.toml) |
| datafrog | 2.0.1 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/datafrog/2.0.1) | [上游清单](https://docs.rs/crate/datafrog/2.0.1/source/Cargo.toml) |
| digest | 0.10.7 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/digest/0.10.7) | [上游清单](https://docs.rs/crate/digest/0.10.7/source/Cargo.toml) |
| elsa | 1.7.1 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/elsa/1.7.1) | [上游清单](https://docs.rs/crate/elsa/1.7.1/source/Cargo.toml) |
| ena | 0.14.2 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/ena/0.14.2) | [上游清单](https://docs.rs/crate/ena/0.14.2/source/Cargo.toml) |
| flate2 | 1.0.28 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/flate2/1.0.28) | [上游清单](https://docs.rs/crate/flate2/1.0.28/source/Cargo.toml) |
| fluent-bundle | 0.15.2 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/fluent-bundle/0.15.2) | [上游清单](https://docs.rs/crate/fluent-bundle/0.15.2/source/Cargo.toml) |
| fluent-langneg | 0.13.0 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/fluent-langneg/0.13.0) | [上游清单](https://docs.rs/crate/fluent-langneg/0.13.0/source/Cargo.toml) |
| fluent-syntax | 0.11.0 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/fluent-syntax/0.11.0) | [上游清单](https://docs.rs/crate/fluent-syntax/0.11.0/source/Cargo.toml) |
| getopts | 0.2.21 | Rust sysroot、Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/getopts/0.2.21) | [上游清单](https://docs.rs/crate/getopts/0.2.21/source/Cargo.toml) |
| gimli | 0.28.1 | Rust sysroot、Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/gimli/0.28.1) | [上游清单](https://docs.rs/crate/gimli/0.28.1/source/Cargo.toml) |
| gsgdt | 0.1.2 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/gsgdt/0.1.2) | [上游清单](https://docs.rs/crate/gsgdt/0.1.2/source/Cargo.toml) |
| hashbrown | 0.13.2 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/hashbrown/0.13.2) | [上游清单](https://docs.rs/crate/hashbrown/0.13.2/source/Cargo.toml) |
| hashbrown | 0.14.3 | Rust sysroot、Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/hashbrown/0.14.3) | [上游清单](https://docs.rs/crate/hashbrown/0.14.3/source/Cargo.toml) |
| icu_list | 1.4.0 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/icu_list/1.4.0) | [上游清单](https://docs.rs/crate/icu_list/1.4.0/source/Cargo.toml) |
| icu_locid | 1.4.0 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/icu_locid/1.4.0) | [上游清单](https://docs.rs/crate/icu_locid/1.4.0/source/Cargo.toml) |
| icu_locid_transform | 1.4.0 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/icu_locid_transform/1.4.0) | [上游清单](https://docs.rs/crate/icu_locid_transform/1.4.0/source/Cargo.toml) |
| indexmap | 2.2.3 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/indexmap/2.2.3) | [上游清单](https://docs.rs/crate/indexmap/2.2.3/source/Cargo.toml) |
| intl-memoizer | 0.5.1 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/intl-memoizer/0.5.1) | [上游清单](https://docs.rs/crate/intl-memoizer/0.5.1/source/Cargo.toml) |
| intl_pluralrules | 7.0.2 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/intl_pluralrules/7.0.2) | [上游清单](https://docs.rs/crate/intl_pluralrules/7.0.2/source/Cargo.toml) |
| itertools | 0.11.0 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/itertools/0.11.0) | [上游清单](https://docs.rs/crate/itertools/0.11.0/source/Cargo.toml) |
| lazy_static | 1.4.0 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/lazy_static/1.4.0) | [上游清单](https://docs.rs/crate/lazy_static/1.4.0/source/Cargo.toml) |
| libc | 0.2.153 | Rust sysroot 内可辨识的版本记录 | [crate](https://crates.io/crates/libc/0.2.153) | [上游清单](https://docs.rs/crate/libc/0.2.153/source/Cargo.toml) |
| litemap | 0.7.2 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/litemap/0.7.2) | [上游清单](https://docs.rs/crate/litemap/0.7.2/source/Cargo.toml) |
| log | 0.4.20 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/log/0.4.20) | [上游清单](https://docs.rs/crate/log/0.4.20/source/Cargo.toml) |
| matchers | 0.1.0 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/matchers/0.1.0) | [上游清单](https://docs.rs/crate/matchers/0.1.0/source/Cargo.toml) |
| md-5 | 0.10.6 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/md-5/0.10.6) | [上游清单](https://docs.rs/crate/md-5/0.10.6/source/Cargo.toml) |
| measureme | 11.0.1 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/measureme/11.0.1) | [上游清单](https://docs.rs/crate/measureme/11.0.1/source/Cargo.toml) |
| memchr | 2.5.0 | Rust sysroot、Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/memchr/2.5.0) | [上游清单](https://docs.rs/crate/memchr/2.5.0/source/Cargo.toml) |
| miniz_oxide | 0.7.2 | Rust sysroot、Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/miniz_oxide/0.7.2) | [上游清单](https://docs.rs/crate/miniz_oxide/0.7.2/source/Cargo.toml) |
| object | 0.32.2 | Rust sysroot、Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/object/0.32.2) | [上游清单](https://docs.rs/crate/object/0.32.2/source/Cargo.toml) |
| odht | 0.3.1 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/odht/0.3.1) | [上游清单](https://docs.rs/crate/odht/0.3.1/source/Cargo.toml) |
| once_cell | 1.19.0 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/once_cell/1.19.0) | [上游清单](https://docs.rs/crate/once_cell/1.19.0/source/Cargo.toml) |
| parking_lot | 0.12.1 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/parking_lot/0.12.1) | [上游清单](https://docs.rs/crate/parking_lot/0.12.1/source/Cargo.toml) |
| parking_lot_core | 0.9.9 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/parking_lot_core/0.9.9) | [上游清单](https://docs.rs/crate/parking_lot_core/0.9.9/source/Cargo.toml) |
| polonius-engine | 0.13.0 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/polonius-engine/0.13.0) | [上游清单](https://docs.rs/crate/polonius-engine/0.13.0/source/Cargo.toml) |
| pulldown-cmark | 0.9.6 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/pulldown-cmark/0.9.6) | [上游清单](https://docs.rs/crate/pulldown-cmark/0.9.6/source/Cargo.toml) |
| punycode | 0.4.1 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/punycode/0.4.1) | [上游清单](https://docs.rs/crate/punycode/0.4.1/source/Cargo.toml) |
| rand | 0.8.5 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/rand/0.8.5) | [上游清单](https://docs.rs/crate/rand/0.8.5/source/Cargo.toml) |
| rand_chacha | 0.3.1 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/rand_chacha/0.3.1) | [上游清单](https://docs.rs/crate/rand_chacha/0.3.1/source/Cargo.toml) |
| rand_core | 0.6.4 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/rand_core/0.6.4) | [上游清单](https://docs.rs/crate/rand_core/0.6.4/source/Cargo.toml) |
| regalloc2 | 0.9.3 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/regalloc2/0.9.3) | [上游清单](https://docs.rs/crate/regalloc2/0.9.3/source/Cargo.toml) |
| regex | 1.9.4 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/regex/1.9.4) | [上游清单](https://docs.rs/crate/regex/1.9.4/source/Cargo.toml) |
| regex-automata | 0.1.10 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/regex-automata/0.1.10) | [上游清单](https://docs.rs/crate/regex-automata/0.1.10/source/Cargo.toml) |
| regex-automata | 0.2.0 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/regex-automata/0.2.0) | [上游清单](https://docs.rs/crate/regex-automata/0.2.0/source/Cargo.toml) |
| regex-automata | 0.3.7 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/regex-automata/0.3.7) | [上游清单](https://docs.rs/crate/regex-automata/0.3.7/source/Cargo.toml) |
| regex-syntax | 0.6.29 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/regex-syntax/0.6.29) | [上游清单](https://docs.rs/crate/regex-syntax/0.6.29/source/Cargo.toml) |
| regex-syntax | 0.7.5 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/regex-syntax/0.7.5) | [上游清单](https://docs.rs/crate/regex-syntax/0.7.5/source/Cargo.toml) |
| rustc-demangle | 0.1.23 | Rust sysroot、Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/rustc-demangle/0.1.23) | [上游清单](https://docs.rs/crate/rustc-demangle/0.1.23/source/Cargo.toml) |
| rustc-rayon | 0.5.0 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/rustc-rayon/0.5.0) | [上游清单](https://docs.rs/crate/rustc-rayon/0.5.0/source/Cargo.toml) |
| rustc-rayon-core | 0.5.0 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/rustc-rayon-core/0.5.0) | [上游清单](https://docs.rs/crate/rustc-rayon-core/0.5.0/source/Cargo.toml) |
| rustc_apfloat | 0.2.0+llvm-462a31f5a5ab | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/rustc_apfloat/0.2.0+llvm-462a31f5a5ab) | [上游清单](https://docs.rs/crate/rustc_apfloat/0.2.0+llvm-462a31f5a5ab/source/Cargo.toml) |
| ruzstd | 0.5.0 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/ruzstd/0.5.0) | [上游清单](https://docs.rs/crate/ruzstd/0.5.0/source/Cargo.toml) |
| scoped-tls | 1.0.1 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/scoped-tls/1.0.1) | [上游清单](https://docs.rs/crate/scoped-tls/1.0.1/source/Cargo.toml) |
| serde_json | 1.0.113 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/serde_json/1.0.113) | [上游清单](https://docs.rs/crate/serde_json/1.0.113/source/Cargo.toml) |
| sha1 | 0.10.6 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/sha1/0.10.6) | [上游清单](https://docs.rs/crate/sha1/0.10.6/source/Cargo.toml) |
| sha2 | 0.10.8 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/sha2/0.10.8) | [上游清单](https://docs.rs/crate/sha2/0.10.8/source/Cargo.toml) |
| sharded-slab | 0.1.7 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/sharded-slab/0.1.7) | [上游清单](https://docs.rs/crate/sharded-slab/0.1.7/source/Cargo.toml) |
| smallvec | 1.13.1 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/smallvec/1.13.1) | [上游清单](https://docs.rs/crate/smallvec/1.13.1/source/Cargo.toml) |
| snap | 1.1.1 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/snap/1.1.1) | [上游清单](https://docs.rs/crate/snap/1.1.1/source/Cargo.toml) |
| stacker | 0.1.15 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/stacker/0.1.15) | [上游清单](https://docs.rs/crate/stacker/0.1.15/source/Cargo.toml) |
| target-lexicon | 0.12.12 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/target-lexicon/0.12.12) | [上游清单](https://docs.rs/crate/target-lexicon/0.12.12/source/Cargo.toml) |
| termcolor | 1.4.1 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/termcolor/1.4.1) | [上游清单](https://docs.rs/crate/termcolor/1.4.1/source/Cargo.toml) |
| thin-vec | 0.2.13 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/thin-vec/0.2.13) | [上游清单](https://docs.rs/crate/thin-vec/0.2.13/source/Cargo.toml) |
| thorin-dwp | 0.7.0 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/thorin-dwp/0.7.0) | [上游清单](https://docs.rs/crate/thorin-dwp/0.7.0/source/Cargo.toml) |
| thread_local | 1.1.7 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/thread_local/1.1.7) | [上游清单](https://docs.rs/crate/thread_local/1.1.7/source/Cargo.toml) |
| time | 0.3.34 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/time/0.3.34) | [上游清单](https://docs.rs/crate/time/0.3.34/source/Cargo.toml) |
| tinystr | 0.7.5 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/tinystr/0.7.5) | [上游清单](https://docs.rs/crate/tinystr/0.7.5/source/Cargo.toml) |
| tinyvec | 1.6.0 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/tinyvec/1.6.0) | [上游清单](https://docs.rs/crate/tinyvec/1.6.0/source/Cargo.toml) |
| tracing-core | 0.1.30 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/tracing-core/0.1.30) | [上游清单](https://docs.rs/crate/tracing-core/0.1.30/source/Cargo.toml) |
| tracing-log | 0.1.4 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/tracing-log/0.1.4) | [上游清单](https://docs.rs/crate/tracing-log/0.1.4/source/Cargo.toml) |
| tracing-subscriber | 0.3.18 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/tracing-subscriber/0.3.18) | [上游清单](https://docs.rs/crate/tracing-subscriber/0.3.18/source/Cargo.toml) |
| tracing-tree | 0.2.5 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/tracing-tree/0.2.5) | [上游清单](https://docs.rs/crate/tracing-tree/0.2.5/source/Cargo.toml) |
| twox-hash | 1.6.3 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/twox-hash/1.6.3) | [上游清单](https://docs.rs/crate/twox-hash/1.6.3/source/Cargo.toml) |
| type-map | 0.4.0 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/type-map/0.4.0) | [上游清单](https://docs.rs/crate/type-map/0.4.0/source/Cargo.toml) |
| unicode-normalization | 0.1.22 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/unicode-normalization/0.1.22) | [上游清单](https://docs.rs/crate/unicode-normalization/0.1.22/source/Cargo.toml) |
| unicode-properties | 0.1.1 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/unicode-properties/0.1.1) | [上游清单](https://docs.rs/crate/unicode-properties/0.1.1/source/Cargo.toml) |
| unicode-script | 0.5.5 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/unicode-script/0.5.5) | [上游清单](https://docs.rs/crate/unicode-script/0.5.5/source/Cargo.toml) |
| unicode-width | 0.1.11 | Rust sysroot、Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/unicode-width/0.1.11) | [上游清单](https://docs.rs/crate/unicode-width/0.1.11/source/Cargo.toml) |
| wasmparser | 0.118.2 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/wasmparser/0.118.2) | [上游清单](https://docs.rs/crate/wasmparser/0.118.2/source/Cargo.toml) |
| zerovec | 0.10.1 | Miri 内可辨识的版本记录 | [crate](https://crates.io/crates/zerovec/0.10.1) | [上游清单](https://docs.rs/crate/zerovec/0.10.1/source/Cargo.toml) |

</details>

以下为 [独立组件包脚本](xtool/component_packs.py) 的清单版本。同一资源也可由配置直接嵌入。组件包版本与内含库版本分别记录。

<details>
<summary>可独立生成的组件与套装（7 项）</summary>

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| official.ios-native-compiler | 0.11.4 | iOS 原生编译器 (Swift 6.3.3 / Clang / LLD) | [组装来源](xtool/component_packs.py) | 组件包 LICENSE 与上述各项声明 |
| official.python-3.11-wasi | 3.11.3 | Python 3.11 (WASI) | [组装来源](xtool/component_packs.py) | 组件包 LICENSE 与上述各项声明 |
| official.quickjs-wasi | 0.10.3 | QuickJS / Node (WASI) | [组装来源](xtool/component_packs.py) | 组件包 LICENSE 与上述各项声明 |
| official.go-yaegi-wasi | 1.0.0 | Go / Yaegi (WASI) | [组装来源](xtool/component_packs.py) | 组件包 LICENSE 与上述各项声明 |
| official.clang-wasi | 0.10.3 | Clang / C++ (WASI) | [组装来源](xtool/component_packs.py) | 组件包 LICENSE 与上述各项声明 |
| official.vue-react-preview | 1.0.0 | Vue 3 / React 18 离线预览组件 | [组装来源](xtool/component_packs.py) | 组件包 LICENSE 与上述各项声明 |
| official.starter-bundle | 1.0.0 | Sauger 轻量化起步套装 | [组装来源](xtool/component_packs.py) | 组件包 LICENSE 与上述各项声明 |

</details>

### 示例和测试夹具

[SaugerLab 的 npm 清单](Examples/SaugerLab/package.json) 和 [Python 清单](Examples/SaugerLab/requirements.txt) 由用户在示例项目中安装。版本范围依赖解析结果，额外测试归档见 [引擎测试](Engine/node_test.go) 和 [依赖测试](Tests/SaugerTests/DependencyTests.swift)。

<details>
<summary>示例与可选测试所用的包（5 项）</summary>

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| is-odd | ^3.0.1，测试指定 3.0.1 | [JavaScript 示例](Examples/SaugerLab/packages.cjs) 直接使用 | [上游](https://www.npmjs.com/package/is-odd/v/3.0.1) | [MIT](https://registry.npmjs.org/is-odd/3.0.1) |
| is-number | ^6.0.0 | 由 is-odd 3.0.1 引入 | [上游](https://www.npmjs.com/package/is-number) | [6.0.0 许可字段](https://registry.npmjs.org/is-number/6.0.0) |
| python-dateutil | 2.9.0.post0 | 示例固定的直接依赖 | [上游](https://pypi.org/project/python-dateutil/2.9.0.post0/) | [双许可声明](https://github.com/dateutil/dateutil/blob/2.9.0.post0/LICENSE) |
| six | >=1.5，测试夹具期望 1.17.0 | python-dateutil 间接引入，[Python 示例](Examples/SaugerLab/packages.py) 直接导入 | [上游](https://pypi.org/project/six/) | [MIT](https://pypi.org/project/six/1.17.0/) |
| left-pad | 测试未指定版本 | 可选本地 npm 测试夹具 | [上游](https://www.npmjs.com/package/left-pad) | [上游声明](https://github.com/stevemao/left-pad) |

</details>

### 原生工具链和应用容器

[Nyxian 准备脚本](xtool/nyxian.py) 从 0.11.4 提取两个框架和 13 个编译器支持库。独立的 [LiveProcess 扩展](xtool/liveprocess.py) 采用部分移植源码，不链接这两个框架。两者的许可范围分别见下表。

<details>
<summary>框架、工具链和容器移植项（11 项）</summary>

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| Nyxian CoreCompiler、MobileDevelopmentKit | 0.11.4 · 0c61cfb57ee3d85d96a7102132db4268bcaa1db3 | 可选原生动态框架、开发头文件和编译资源 | [上游](https://github.com/emexlab/Nyxian/tree/0c61cfb57ee3d85d96a7102132db4268bcaa1db3/Frameworks) | [脚本提取的 MIT 声明](xtool/nyxian.py)，另见 CFRuntime |
| LLVM-On-iOS | c2becf9cd633094221cbc37c487117344c8c8aae | 原生编译器上游构建脚本来源 | [上游](https://github.com/emexlab/LLVM-On-iOS/tree/c2becf9cd633094221cbc37c487117344c8c8aae) | [MIT](https://github.com/emexlab/LLVM-On-iOS/blob/c2becf9cd633094221cbc37c487117344c8c8aae/LICENSE) |
| Swift、SwiftSyntax | swift-6.3.3-RELEASE | 编译支持库和 Swift 头文件 | [Swift](https://github.com/swiftlang/swift/tree/swift-6.3.3-RELEASE) · [SwiftSyntax](https://github.com/swiftlang/swift-syntax/tree/swift-6.3.3-RELEASE) | [Swift 例外](https://github.com/swiftlang/swift/blob/swift-6.3.3-RELEASE/LICENSE.txt) · [SwiftSyntax 声明](https://github.com/swiftlang/swift-syntax/blob/swift-6.3.3-RELEASE/LICENSE.txt) |
| LLVM、Clang、LLD | swift-6.3.3-RELEASE | MDK 原生编译与链接、Clang 头文件 | [上游](https://github.com/swiftlang/llvm-project/tree/swift-6.3.3-RELEASE) | Apache-2.0 含例外，[三份固定许可](xtool/nyxian.py) |
| compiler-rt | 21.1.8 | 从源码构建 ARM64 内建函数库 libclang_rt.ios.a | [上游](https://github.com/llvm/llvm-project/tree/llvmorg-21.1.8/compiler-rt) | [Apache-2.0 WITH LLVM-exception](https://github.com/llvm/llvm-project/blob/llvmorg-21.1.8/compiler-rt/LICENSE.TXT) |
| Apple CFRuntime.h | 头文件随 Nyxian 0.11.4，许可文本取自 CF dc54c6bb1c1e5e0b9486c1d26dd5bef110b20bf3 | 仅原生编译工具链头文件 | [上游](https://github.com/emexlab/Nyxian/blob/0c61cfb57ee3d85d96a7102132db4268bcaa1db3/Frameworks/CoreCompiler/CFRuntime.h) | [APSL 2.0](https://github.com/apple-oss-distributions/CF/blob/dc54c6bb1c1e5e0b9486c1d26dd5bef110b20bf3/APPLE_LICENSE) |
| cmark | 随 Swift 6.3.3 工具链声明 | 包括 Houdini、utf8proc 等来源，未单独确认动态链接 | [上游](https://github.com/swiftlang/swift-cmark) | [完整复合声明](xtool/native/cmark.txt) |
| LiveContainer | e852c6481882be5454e22e22cb58dfbb13cfa7ef | 移植到 [LiveProcess](LiveProcess) 与 [宿主桥接](Sources/LiveContainerBridge) | [上游](https://github.com/LiveContainer/LiveContainer/tree/e852c6481882be5454e22e22cb58dfbb13cfa7ef) | [AGPL-3.0 与文件清单](Notices/LiveContainer/README.txt) |
| Nyxian 容器参考 | 0.11.4 · 0c61cfb57ee3d85d96a7102132db4268bcaa1db3 | 容器架构和部分辅助代码来源 | [上游](https://github.com/emexlab/Nyxian/tree/0c61cfb57ee3d85d96a7102132db4268bcaa1db3) | [AGPL-3.0-or-later，另列 MIT 文件](Notices/LiveContainer/README.txt) |
| litehook | Nyxian 0.11.4 版本及 LiveContainer 补充，后者未单列修订 | [扩展内 C 源码](LiveProcess/Bootstrap/litehook.c) | [上游](https://github.com/LiveContainer/litehook) | [MIT](Notices/LiveContainer/README.txt) |
| Mach MIG 生成代码 | bootstrap_cmds-129，经 LiveContainer e852c648 | 扩展的 mach_excServer 源文件 | [上游](https://github.com/apple-oss-distributions/bootstrap_cmds) | [移植记录](Notices/LiveContainer/README.txt) |

</details>

<details>
<summary>原生编译支持动态库（13 项）</summary>

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| lib_CompilerSwiftBasicFormat.dylib | swift-6.3.3-RELEASE | Nyxian 0.11.4 动态依赖 | [SwiftSyntax](https://github.com/swiftlang/swift-syntax/tree/swift-6.3.3-RELEASE) | [许可文件](https://github.com/swiftlang/swift-syntax/blob/swift-6.3.3-RELEASE/LICENSE.txt) |
| lib_CompilerSwiftCompilerPluginMessageHandling.dylib | swift-6.3.3-RELEASE | Nyxian 0.11.4 动态依赖 | [SwiftSyntax](https://github.com/swiftlang/swift-syntax/tree/swift-6.3.3-RELEASE) | [许可文件](https://github.com/swiftlang/swift-syntax/blob/swift-6.3.3-RELEASE/LICENSE.txt) |
| lib_CompilerSwiftDiagnostics.dylib | swift-6.3.3-RELEASE | Nyxian 0.11.4 动态依赖 | [SwiftSyntax](https://github.com/swiftlang/swift-syntax/tree/swift-6.3.3-RELEASE) | [许可文件](https://github.com/swiftlang/swift-syntax/blob/swift-6.3.3-RELEASE/LICENSE.txt) |
| lib_CompilerSwiftIDEUtils.dylib | swift-6.3.3-RELEASE | Nyxian 0.11.4 动态依赖 | [SwiftSyntax](https://github.com/swiftlang/swift-syntax/tree/swift-6.3.3-RELEASE) | [许可文件](https://github.com/swiftlang/swift-syntax/blob/swift-6.3.3-RELEASE/LICENSE.txt) |
| lib_CompilerSwiftIfConfig.dylib | swift-6.3.3-RELEASE | Nyxian 0.11.4 动态依赖 | [SwiftSyntax](https://github.com/swiftlang/swift-syntax/tree/swift-6.3.3-RELEASE) | [许可文件](https://github.com/swiftlang/swift-syntax/blob/swift-6.3.3-RELEASE/LICENSE.txt) |
| lib_CompilerSwiftLexicalLookup.dylib | swift-6.3.3-RELEASE | Nyxian 0.11.4 动态依赖 | [SwiftSyntax](https://github.com/swiftlang/swift-syntax/tree/swift-6.3.3-RELEASE) | [许可文件](https://github.com/swiftlang/swift-syntax/blob/swift-6.3.3-RELEASE/LICENSE.txt) |
| lib_CompilerSwiftOperators.dylib | swift-6.3.3-RELEASE | Nyxian 0.11.4 动态依赖 | [SwiftSyntax](https://github.com/swiftlang/swift-syntax/tree/swift-6.3.3-RELEASE) | [许可文件](https://github.com/swiftlang/swift-syntax/blob/swift-6.3.3-RELEASE/LICENSE.txt) |
| lib_CompilerSwiftParser.dylib | swift-6.3.3-RELEASE | Nyxian 0.11.4 动态依赖 | [SwiftSyntax](https://github.com/swiftlang/swift-syntax/tree/swift-6.3.3-RELEASE) | [许可文件](https://github.com/swiftlang/swift-syntax/blob/swift-6.3.3-RELEASE/LICENSE.txt) |
| lib_CompilerSwiftParserDiagnostics.dylib | swift-6.3.3-RELEASE | Nyxian 0.11.4 动态依赖 | [SwiftSyntax](https://github.com/swiftlang/swift-syntax/tree/swift-6.3.3-RELEASE) | [许可文件](https://github.com/swiftlang/swift-syntax/blob/swift-6.3.3-RELEASE/LICENSE.txt) |
| lib_CompilerSwiftSyntax.dylib | swift-6.3.3-RELEASE | Nyxian 0.11.4 动态依赖 | [SwiftSyntax](https://github.com/swiftlang/swift-syntax/tree/swift-6.3.3-RELEASE) | [许可文件](https://github.com/swiftlang/swift-syntax/blob/swift-6.3.3-RELEASE/LICENSE.txt) |
| lib_CompilerSwiftSyntaxBuilder.dylib | swift-6.3.3-RELEASE | Nyxian 0.11.4 动态依赖 | [SwiftSyntax](https://github.com/swiftlang/swift-syntax/tree/swift-6.3.3-RELEASE) | [许可文件](https://github.com/swiftlang/swift-syntax/blob/swift-6.3.3-RELEASE/LICENSE.txt) |
| lib_CompilerSwiftSyntaxMacroExpansion.dylib | swift-6.3.3-RELEASE | Nyxian 0.11.4 动态依赖 | [SwiftSyntax](https://github.com/swiftlang/swift-syntax/tree/swift-6.3.3-RELEASE) | [许可文件](https://github.com/swiftlang/swift-syntax/blob/swift-6.3.3-RELEASE/LICENSE.txt) |
| lib_CompilerSwiftSyntaxMacros.dylib | swift-6.3.3-RELEASE | Nyxian 0.11.4 动态依赖 | [SwiftSyntax](https://github.com/swiftlang/swift-syntax/tree/swift-6.3.3-RELEASE) | [许可文件](https://github.com/swiftlang/swift-syntax/blob/swift-6.3.3-RELEASE/LICENSE.txt) |

</details>

## 手机助手

以下原生依赖按 [源码选取](SkyPhone/prepare.py)、[模块构建](SkyPhone/Validation/check-modules.sh) 和 [xtool 链接清单](xtool/skyphone.py) 核对。原生输入包含 21 个 Swift 设备模块、2 个 C/C++ 包装对象及 1 个 Rust 静态库。普通版和 Lite 的实时活动扩展不需要这组输入。

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| SkyPhone / CellUse | 42217f274467e1bb375b81fd816a3a921d20c469 | CellUse、现有本机回环验证代码、PhoneProbeCore、PhoneProbeRouting、CellUseRuntime 和 SkyVoice | [上游](https://github.com/anandx/skydive-ios/tree/42217f274467e1bb375b81fd816a3a921d20c469) | [Apache-2.0](Notices/SkyPhone/LICENSE) · [选用范围](Notices/SkyPhone/SAUGER.md) |
| Device Hub iOS | 1fcdfb0a6799b62f05625d0cbb359bec57256b94 | DeviceHubCore、Diagnostics、Client、Persistence、Media、Transport、Live 及 DeviceHubFFI | [上游](https://github.com/JaviSoto/device-hub-ios/tree/1fcdfb0a6799b62f05625d0cbb359bec57256b94) | [MIT](Notices/SkyPhone/DeviceHub-MIT.txt) |
| idevice | a64b8867815b3da17b5c927531bdba877e8456ef | Device Hub 固定源码与补丁，经 FFI 连接设备 | [上游](https://github.com/jkcoxson/idevice/tree/a64b8867815b3da17b5c927531bdba877e8456ef) | [MIT](https://github.com/JaviSoto/device-hub-ios/blob/1fcdfb0a6799b62f05625d0cbb359bec57256b94/Licenses/idevice-MIT.txt) |
| FluidAudio | 0.18.8 · 7e73ea3099706a21cf06e478c4440d1e9cdd0830 | SkyVoice 的 SwiftPM 直接依赖，启用 TTS，含 FluidAudio、LuxTtsG2pResources | [上游](https://github.com/FluidInference/FluidAudio/tree/7e73ea3099706a21cf06e478c4440d1e9cdd0830) | [Apache-2.0](Notices/SkyPhone/SkyVoice.txt) |
| fastcluster、FastClusterWrapper | 随 FluidAudio 0.18.8 | C++ 包装对象随链接参数传入，未证实启用说话人分离 | [fastcluster](https://github.com/fastcluster/fastcluster) · [包装源码](https://github.com/FluidInference/FluidAudio/tree/7e73ea3099706a21cf06e478c4440d1e9cdd0830/Sources/FastClusterWrapper) | [BSD-2-Clause 声明](Notices/SkyPhone/SkyVoice.txt) |
| MachTaskSelfWrapper | 随 FluidAudio 0.18.8 | Mach 接口 C 包装对象 | [上游](https://github.com/FluidInference/FluidAudio/tree/7e73ea3099706a21cf06e478c4440d1e9cdd0830/Sources/MachTaskSelfWrapper) | [FluidAudio 许可](https://github.com/FluidInference/FluidAudio/blob/7e73ea3099706a21cf06e478c4440d1e9cdd0830/LICENSE) |

### SwiftPM

[DeviceHubKit 锁文件](https://github.com/JaviSoto/device-hub-ios/blob/1fcdfb0a6799b62f05625d0cbb359bec57256b94/Packages/DeviceHubKit/Package.resolved) 的 15 项也出现在 [Runtime 精确约束](https://github.com/anandx/skydive-ios/blob/42217f274467e1bb375b81fd816a3a921d20c469/Runtime/Package.swift) 中。另有 [Voice 清单](https://github.com/anandx/skydive-ios/blob/42217f274467e1bb375b81fd816a3a921d20c469/Voice/Package.swift) 单独固定的 FluidAudio，见上表。

<details>
<summary>DeviceHubKit 全部固定依赖（15 项）</summary>

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| combine-schedulers | 1.2.0 · dcccb979a2183b8df3334237e3dc1ae2b4116a86 | 间接，CombineSchedulers | [固定修订](https://github.com/pointfreeco/combine-schedulers/tree/dcccb979a2183b8df3334237e3dc1ae2b4116a86) | [MIT](https://github.com/JaviSoto/device-hub-ios/blob/1fcdfb0a6799b62f05625d0cbb359bec57256b94/Licenses/Swift.md) |
| swift-case-paths | 1.9.1 · 794f4b0a9cf32042592388d014f6a1ea987d323a | 上游锁定，未见 xtool 设备链接项 | [固定修订](https://github.com/pointfreeco/swift-case-paths/tree/794f4b0a9cf32042592388d014f6a1ea987d323a) | [MIT](https://github.com/JaviSoto/device-hub-ios/blob/1fcdfb0a6799b62f05625d0cbb359bec57256b94/Licenses/Swift.md) |
| swift-clocks | 1.1.0 · 72d749bf341b78851203066ab421869b783ec42a | 间接，Clocks | [固定修订](https://github.com/pointfreeco/swift-clocks/tree/72d749bf341b78851203066ab421869b783ec42a) | [MIT](https://github.com/JaviSoto/device-hub-ios/blob/1fcdfb0a6799b62f05625d0cbb359bec57256b94/Licenses/Swift.md) |
| swift-collections | 1.6.0 · a0cb0954ecb21e4e31b0070e6ed5674e8556685a | 上游锁定，未见 xtool 设备链接项 | [固定修订](https://github.com/apple/swift-collections/tree/a0cb0954ecb21e4e31b0070e6ed5674e8556685a) | [Apache-2.0 with Swift Runtime Library Exception](https://github.com/JaviSoto/device-hub-ios/blob/1fcdfb0a6799b62f05625d0cbb359bec57256b94/Licenses/Swift.md) |
| swift-composable-architecture | 1.26.1 · ead11e04e5011c437722c1990d22f80d87056978 | 上游锁定，未见 xtool 设备链接项 | [固定修订](https://github.com/pointfreeco/swift-composable-architecture/tree/ead11e04e5011c437722c1990d22f80d87056978) | [MIT](https://github.com/JaviSoto/device-hub-ios/blob/1fcdfb0a6799b62f05625d0cbb359bec57256b94/Licenses/Swift.md) |
| swift-concurrency-extras | 1.4.0 · a90e2e40a7a840a853dd29e57cbef5dbb72c9d5b | 间接，ConcurrencyExtras | [固定修订](https://github.com/pointfreeco/swift-concurrency-extras/tree/a90e2e40a7a840a853dd29e57cbef5dbb72c9d5b) | [MIT](https://github.com/JaviSoto/device-hub-ios/blob/1fcdfb0a6799b62f05625d0cbb359bec57256b94/Licenses/Swift.md) |
| swift-custom-dump | 1.6.1 · a8cd6c976f335ed361dcecddb0dc39ebda51bc3e | 上游锁定，未见 xtool 设备链接项 | [固定修订](https://github.com/pointfreeco/swift-custom-dump/tree/a8cd6c976f335ed361dcecddb0dc39ebda51bc3e) | [MIT](https://github.com/JaviSoto/device-hub-ios/blob/1fcdfb0a6799b62f05625d0cbb359bec57256b94/Licenses/Swift.md) |
| swift-dependencies | 1.14.1 · 8dc1fbf2f6255a73dec53b4648164884898db4c5 | 直接，Dependencies、DependenciesMacros 及构建宏 | [固定修订](https://github.com/pointfreeco/swift-dependencies/tree/8dc1fbf2f6255a73dec53b4648164884898db4c5) | [MIT](https://github.com/JaviSoto/device-hub-ios/blob/1fcdfb0a6799b62f05625d0cbb359bec57256b94/Licenses/Swift.md) |
| swift-identified-collections | 1.1.1 · 322d9ffeeba85c9f7c4984b39422ec7cc3c56597 | 上游锁定，未见 xtool 设备链接项 | [固定修订](https://github.com/pointfreeco/swift-identified-collections/tree/322d9ffeeba85c9f7c4984b39422ec7cc3c56597) | [MIT](https://github.com/JaviSoto/device-hub-ios/blob/1fcdfb0a6799b62f05625d0cbb359bec57256b94/Licenses/Swift.md) |
| swift-navigation | 2.10.3 · fad75807c596fecd724b0fc81cd61c94008faad4 | 上游锁定，未见 xtool 设备链接项 | [固定修订](https://github.com/pointfreeco/swift-navigation/tree/fad75807c596fecd724b0fc81cd61c94008faad4) | [MIT](https://github.com/JaviSoto/device-hub-ios/blob/1fcdfb0a6799b62f05625d0cbb359bec57256b94/Licenses/Swift.md) |
| swift-perception | 2.0.11 · de219a1cf34e958134e75a9ebb134cf09bf52fc6 | 上游锁定，未见 xtool 设备链接项 | [固定修订](https://github.com/pointfreeco/swift-perception/tree/de219a1cf34e958134e75a9ebb134cf09bf52fc6) | [MIT](https://github.com/JaviSoto/device-hub-ios/blob/1fcdfb0a6799b62f05625d0cbb359bec57256b94/Licenses/Swift.md) |
| swift-sharing | 2.9.1 · 8244fe63bf43e58188ab13851ad693eecf6a9e90 | 上游锁定，未见 xtool 设备链接项 | [固定修订](https://github.com/pointfreeco/swift-sharing/tree/8244fe63bf43e58188ab13851ad693eecf6a9e90) | [MIT](https://github.com/JaviSoto/device-hub-ios/blob/1fcdfb0a6799b62f05625d0cbb359bec57256b94/Licenses/Swift.md) |
| swift-snapshot-testing | 1.19.3 · 1bc16f430d8410e7f087d4c787767b26fd32fe30 | 上游锁定，未见 xtool 设备链接项 | [固定修订](https://github.com/pointfreeco/swift-snapshot-testing/tree/1bc16f430d8410e7f087d4c787767b26fd32fe30) | [MIT](https://github.com/JaviSoto/device-hub-ios/blob/1fcdfb0a6799b62f05625d0cbb359bec57256b94/Licenses/Swift.md) |
| swift-syntax | 603.0.2 · 79e4b74a295b6eb74a8b585e3a39d29e70c1dbd1 | 宿主宏插件与版本模块，未列入设备对象 | [固定修订](https://github.com/swiftlang/swift-syntax/tree/79e4b74a295b6eb74a8b585e3a39d29e70c1dbd1) | [Apache-2.0 with Swift Runtime Library Exception](https://github.com/JaviSoto/device-hub-ios/blob/1fcdfb0a6799b62f05625d0cbb359bec57256b94/Licenses/Swift.md) |
| xctest-dynamic-overlay | 1.11.0 · 8f6abcf4c8950e2679d5b2fee4ca284fd7c34886 | 直接，IssueReporting 和 XCTestDynamicOverlay | [固定修订](https://github.com/pointfreeco/xctest-dynamic-overlay/tree/8f6abcf4c8950e2679d5b2fee4ca284fd7c34886) | [MIT](https://github.com/JaviSoto/device-hub-ios/blob/1fcdfb0a6799b62f05625d0cbb359bec57256b94/Licenses/Swift.md) |

</details>

### Rust 和 DeviceHubFFI

[Device Hub Cargo.lock](https://github.com/JaviSoto/device-hub-ios/blob/1fcdfb0a6799b62f05625d0cbb359bec57256b94/Rust/Cargo.lock) 与 [FFI 清单](https://github.com/JaviSoto/device-hub-ios/blob/1fcdfb0a6799b62f05625d0cbb359bec57256b94/Rust/DeviceHubFFI/Cargo.toml) 经 [本地配对适配](SkyPhone/Validation/pairing_guard.py) 增加对已有 libc 的直接依赖，177 个包名与版本组合不变。适配后的锁文件 SHA-256 为 `ce82fc84b52354c354f8d484692c4be17fddeefea128d78ca9fa155d729e02f9`。

对照 [已记录的设备静态库](docs/skyphone.md)（SHA-256 为 `6764186ddc7e1707b6834be615022d603a10b4fb501ff986778d1288280ff380`）的归档成员和同一构建的 Cargo 依赖文件，115 项有对应对象，5 项仅能确认目标编译，19 项用于宿主，38 项仅在锁文件确认。归档成员无法证明最终应用保留了所有符号。注册表包按锁文件校验和核对原始归档，许可列取 Cargo.toml 的 license 或 license-file 字段。

<details>
<summary>FFI 本体及直接依赖（12 项）</summary>

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| crc32fast | 1.5.0 | 直接依赖，静态库含对象 | [crates.io](https://crates.io/crates/crc32fast/1.5.0) | [MIT OR Apache-2.0](https://docs.rs/crate/crc32fast/1.5.0/source/Cargo.toml) |
| device-hub-ffi | 0.1.0 | FFI 入口，静态库含对象 | [Device Hub](https://github.com/JaviSoto/device-hub-ios/tree/1fcdfb0a6799b62f05625d0cbb359bec57256b94/Rust/DeviceHubFFI) | [MIT](Notices/SkyPhone/DeviceHub-MIT.txt) |
| ed25519-dalek | 2.2.0 | 直接依赖，静态库含对象 | [crates.io](https://crates.io/crates/ed25519-dalek/2.2.0) | [BSD-3-Clause](https://docs.rs/crate/ed25519-dalek/2.2.0/source/Cargo.toml) |
| idevice | 0.1.65 | 直接依赖，静态库含对象 | [idevice](https://github.com/jkcoxson/idevice/tree/a64b8867815b3da17b5c927531bdba877e8456ef) | [MIT](https://github.com/JaviSoto/device-hub-ios/blob/1fcdfb0a6799b62f05625d0cbb359bec57256b94/Licenses/idevice-MIT.txt) |
| libc | 0.2.189 | 直接依赖，静态库含对象 | [crates.io](https://crates.io/crates/libc/0.2.189) | [MIT OR Apache-2.0](https://docs.rs/crate/libc/0.2.189/source/Cargo.toml) |
| plist | 1.10.0 | 直接依赖，静态库含对象 | [crates.io](https://crates.io/crates/plist/1.10.0) | [MIT](https://docs.rs/crate/plist/1.10.0/source/Cargo.toml) |
| serde | 1.0.229 | 直接依赖，静态库含对象 | [crates.io](https://crates.io/crates/serde/1.0.229) | [MIT OR Apache-2.0](https://docs.rs/crate/serde/1.0.229/source/Cargo.toml) |
| serde_json | 1.0.151 | 直接依赖，静态库含对象 | [crates.io](https://crates.io/crates/serde_json/1.0.151) | [MIT OR Apache-2.0](https://docs.rs/crate/serde_json/1.0.151/source/Cargo.toml) |
| socket2 | 0.6.5 | 直接依赖，静态库含对象 | [crates.io](https://crates.io/crates/socket2/0.6.5) | [MIT OR Apache-2.0](https://docs.rs/crate/socket2/0.6.5/source/Cargo.toml) |
| tokio | 1.53.1 | 直接依赖，静态库含对象 | [crates.io](https://crates.io/crates/tokio/1.53.1) | [MIT](https://docs.rs/crate/tokio/1.53.1/source/Cargo.toml) |
| uuid | 1.24.0 | 直接依赖，静态库含对象 | [crates.io](https://crates.io/crates/uuid/1.24.0) | [Apache-2.0 OR MIT](https://docs.rs/crate/uuid/1.24.0/source/Cargo.toml) |
| zeroize | 1.9.0 | 直接依赖，静态库含对象 | [crates.io](https://crates.io/crates/zeroize/1.9.0) | [Apache-2.0 OR MIT](https://docs.rs/crate/zeroize/1.9.0/source/Cargo.toml) |

</details>

<details>
<summary>设备目标的间接依赖（108 项）</summary>

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| adler2 | 2.0.1 | 传递依赖，仅证实目标编译 | [crates.io](https://crates.io/crates/adler2/2.0.1) | [0BSD OR MIT OR Apache-2.0](https://docs.rs/crate/adler2/2.0.1/source/Cargo.toml) |
| aead | 0.5.2 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/aead/0.5.2) | [MIT OR Apache-2.0](https://docs.rs/crate/aead/0.5.2/source/Cargo.toml) |
| aes | 0.8.4 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/aes/0.8.4) | [MIT OR Apache-2.0](https://docs.rs/crate/aes/0.8.4/source/Cargo.toml) |
| async-stream | 0.3.6 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/async-stream/0.3.6) | [MIT](https://docs.rs/crate/async-stream/0.3.6/source/Cargo.toml) |
| base64 | 0.21.7 | 传递依赖，仅证实目标编译 | [crates.io](https://crates.io/crates/base64/0.21.7) | [MIT OR Apache-2.0](https://docs.rs/crate/base64/0.21.7/source/Cargo.toml) |
| base64 | 0.22.1 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/base64/0.22.1) | [MIT OR Apache-2.0](https://docs.rs/crate/base64/0.22.1/source/Cargo.toml) |
| base64ct | 1.8.3 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/base64ct/1.8.3) | [Apache-2.0 OR MIT](https://docs.rs/crate/base64ct/1.8.3/source/Cargo.toml) |
| block-buffer | 0.10.4 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/block-buffer/0.10.4) | [MIT OR Apache-2.0](https://docs.rs/crate/block-buffer/0.10.4/source/Cargo.toml) |
| block-padding | 0.3.3 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/block-padding/0.3.3) | [MIT OR Apache-2.0](https://docs.rs/crate/block-padding/0.3.3/source/Cargo.toml) |
| bytes | 1.12.1 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/bytes/1.12.1) | [MIT](https://docs.rs/crate/bytes/1.12.1/source/Cargo.toml) |
| cbc | 0.1.2 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/cbc/0.1.2) | [MIT OR Apache-2.0](https://docs.rs/crate/cbc/0.1.2/source/Cargo.toml) |
| cfg-if | 1.0.4 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/cfg-if/1.0.4) | [MIT OR Apache-2.0](https://docs.rs/crate/cfg-if/1.0.4/source/Cargo.toml) |
| chacha20 | 0.9.1 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/chacha20/0.9.1) | [Apache-2.0 OR MIT](https://docs.rs/crate/chacha20/0.9.1/source/Cargo.toml) |
| chacha20 | 0.10.1 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/chacha20/0.10.1) | [MIT OR Apache-2.0](https://docs.rs/crate/chacha20/0.10.1/source/Cargo.toml) |
| chacha20poly1305 | 0.10.1 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/chacha20poly1305/0.10.1) | [Apache-2.0 OR MIT](https://docs.rs/crate/chacha20poly1305/0.10.1/source/Cargo.toml) |
| cipher | 0.4.4 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/cipher/0.4.4) | [MIT OR Apache-2.0](https://docs.rs/crate/cipher/0.4.4/source/Cargo.toml) |
| const-oid | 0.9.6 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/const-oid/0.9.6) | [Apache-2.0 OR MIT](https://docs.rs/crate/const-oid/0.9.6/source/Cargo.toml) |
| cpufeatures | 0.2.17 | 传递依赖，仅证实目标编译 | [crates.io](https://crates.io/crates/cpufeatures/0.2.17) | [MIT OR Apache-2.0](https://docs.rs/crate/cpufeatures/0.2.17/source/Cargo.toml) |
| crypto-common | 0.1.7 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/crypto-common/0.1.7) | [MIT OR Apache-2.0](https://docs.rs/crate/crypto-common/0.1.7/source/Cargo.toml) |
| curve25519-dalek | 4.1.3 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/curve25519-dalek/4.1.3) | [BSD-3-Clause](https://docs.rs/crate/curve25519-dalek/4.1.3/source/Cargo.toml) |
| der | 0.7.10 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/der/0.7.10) | [Apache-2.0 OR MIT](https://docs.rs/crate/der/0.7.10/source/Cargo.toml) |
| deranged | 0.5.8 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/deranged/0.5.8) | [MIT OR Apache-2.0](https://docs.rs/crate/deranged/0.5.8/source/Cargo.toml) |
| digest | 0.10.7 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/digest/0.10.7) | [MIT OR Apache-2.0](https://docs.rs/crate/digest/0.10.7/source/Cargo.toml) |
| ed25519 | 2.2.3 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/ed25519/2.2.3) | [Apache-2.0 OR MIT](https://docs.rs/crate/ed25519/2.2.3/source/Cargo.toml) |
| equivalent | 1.0.2 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/equivalent/1.0.2) | [Apache-2.0 OR MIT](https://docs.rs/crate/equivalent/1.0.2/source/Cargo.toml) |
| flate2 | 1.1.9 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/flate2/1.1.9) | [MIT OR Apache-2.0](https://docs.rs/crate/flate2/1.1.9/source/Cargo.toml) |
| futures | 0.3.33 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/futures/0.3.33) | [MIT OR Apache-2.0](https://docs.rs/crate/futures/0.3.33/source/Cargo.toml) |
| futures-channel | 0.3.33 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/futures-channel/0.3.33) | [MIT OR Apache-2.0](https://docs.rs/crate/futures-channel/0.3.33/source/Cargo.toml) |
| futures-core | 0.3.33 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/futures-core/0.3.33) | [MIT OR Apache-2.0](https://docs.rs/crate/futures-core/0.3.33/source/Cargo.toml) |
| futures-executor | 0.3.33 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/futures-executor/0.3.33) | [MIT OR Apache-2.0](https://docs.rs/crate/futures-executor/0.3.33/source/Cargo.toml) |
| futures-io | 0.3.33 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/futures-io/0.3.33) | [MIT OR Apache-2.0](https://docs.rs/crate/futures-io/0.3.33/source/Cargo.toml) |
| futures-sink | 0.3.33 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/futures-sink/0.3.33) | [MIT OR Apache-2.0](https://docs.rs/crate/futures-sink/0.3.33/source/Cargo.toml) |
| futures-task | 0.3.33 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/futures-task/0.3.33) | [MIT OR Apache-2.0](https://docs.rs/crate/futures-task/0.3.33/source/Cargo.toml) |
| futures-util | 0.3.33 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/futures-util/0.3.33) | [MIT OR Apache-2.0](https://docs.rs/crate/futures-util/0.3.33/source/Cargo.toml) |
| generic-array | 0.14.7 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/generic-array/0.14.7) | [MIT](https://docs.rs/crate/generic-array/0.14.7/source/Cargo.toml) |
| getrandom | 0.2.17 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/getrandom/0.2.17) | [MIT OR Apache-2.0](https://docs.rs/crate/getrandom/0.2.17/source/Cargo.toml) |
| getrandom | 0.3.4 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/getrandom/0.3.4) | [MIT OR Apache-2.0](https://docs.rs/crate/getrandom/0.3.4/source/Cargo.toml) |
| getrandom | 0.4.3 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/getrandom/0.4.3) | [MIT OR Apache-2.0](https://docs.rs/crate/getrandom/0.4.3/source/Cargo.toml) |
| hashbrown | 0.17.1 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/hashbrown/0.17.1) | [MIT OR Apache-2.0](https://docs.rs/crate/hashbrown/0.17.1/source/Cargo.toml) |
| hkdf | 0.12.4 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/hkdf/0.12.4) | [MIT OR Apache-2.0](https://docs.rs/crate/hkdf/0.12.4/source/Cargo.toml) |
| hmac | 0.12.1 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/hmac/0.12.1) | [MIT OR Apache-2.0](https://docs.rs/crate/hmac/0.12.1/source/Cargo.toml) |
| idevice-srp | 0.6.0 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/idevice-srp/0.6.0) | [MIT OR Apache-2.0](https://docs.rs/crate/idevice-srp/0.6.0/source/Cargo.toml) |
| indexmap | 2.14.0 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/indexmap/2.14.0) | [Apache-2.0 OR MIT](https://docs.rs/crate/indexmap/2.14.0/source/Cargo.toml) |
| inout | 0.1.4 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/inout/0.1.4) | [MIT OR Apache-2.0](https://docs.rs/crate/inout/0.1.4/source/Cargo.toml) |
| itoa | 1.0.18 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/itoa/1.0.18) | [MIT OR Apache-2.0](https://docs.rs/crate/itoa/1.0.18/source/Cargo.toml) |
| jktcp | 0.1.6 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/jktcp/0.1.6) | [MIT](https://docs.rs/crate/jktcp/0.1.6/source/Cargo.toml) |
| lazy_static | 1.5.0 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/lazy_static/1.5.0) | [MIT OR Apache-2.0](https://docs.rs/crate/lazy_static/1.5.0/source/Cargo.toml) |
| libm | 0.2.16 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/libm/0.2.16) | [MIT](https://docs.rs/crate/libm/0.2.16/source/Cargo.toml) |
| md-5 | 0.10.6 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/md-5/0.10.6) | [MIT OR Apache-2.0](https://docs.rs/crate/md-5/0.10.6/source/Cargo.toml) |
| memchr | 2.8.3 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/memchr/2.8.3) | [Unlicense OR MIT](https://docs.rs/crate/memchr/2.8.3/source/Cargo.toml) |
| miniz_oxide | 0.8.9 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/miniz_oxide/0.8.9) | [MIT OR Zlib OR Apache-2.0](https://docs.rs/crate/miniz_oxide/0.8.9/source/Cargo.toml) |
| mio | 1.2.2 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/mio/1.2.2) | [MIT](https://docs.rs/crate/mio/1.2.2/source/Cargo.toml) |
| ns-keyed-archive | 0.1.5 | 传递依赖，仅证实目标编译 | [crates.io](https://crates.io/crates/ns-keyed-archive/0.1.5) | [MIT OR Apache-2.0](https://docs.rs/crate/ns-keyed-archive/0.1.5/source/Cargo.toml) |
| nskeyedarchiver_converter | 0.1.3 | 传递依赖，仅证实目标编译 | [crates.io](https://crates.io/crates/nskeyedarchiver_converter/0.1.3) | [MIT OR Apache-2.0](https://docs.rs/crate/nskeyedarchiver_converter/0.1.3/source/Cargo.toml) |
| num-bigint | 0.4.8 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/num-bigint/0.4.8) | [MIT OR Apache-2.0](https://docs.rs/crate/num-bigint/0.4.8/source/Cargo.toml) |
| num-bigint-dig | 0.8.6 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/num-bigint-dig/0.8.6) | [MIT/Apache-2.0](https://docs.rs/crate/num-bigint-dig/0.8.6/source/Cargo.toml) |
| num-conv | 0.2.2 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/num-conv/0.2.2) | [MIT OR Apache-2.0](https://docs.rs/crate/num-conv/0.2.2/source/Cargo.toml) |
| num-integer | 0.1.46 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/num-integer/0.1.46) | [MIT OR Apache-2.0](https://docs.rs/crate/num-integer/0.1.46/source/Cargo.toml) |
| num-iter | 0.1.46 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/num-iter/0.1.46) | [MIT OR Apache-2.0](https://docs.rs/crate/num-iter/0.1.46/source/Cargo.toml) |
| num-traits | 0.2.19 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/num-traits/0.2.19) | [MIT OR Apache-2.0](https://docs.rs/crate/num-traits/0.2.19/source/Cargo.toml) |
| once_cell | 1.21.4 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/once_cell/1.21.4) | [MIT OR Apache-2.0](https://docs.rs/crate/once_cell/1.21.4/source/Cargo.toml) |
| opaque-debug | 0.3.1 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/opaque-debug/0.3.1) | [MIT OR Apache-2.0](https://docs.rs/crate/opaque-debug/0.3.1/source/Cargo.toml) |
| pem-rfc7468 | 0.7.0 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/pem-rfc7468/0.7.0) | [Apache-2.0 OR MIT](https://docs.rs/crate/pem-rfc7468/0.7.0/source/Cargo.toml) |
| pin-project-lite | 0.2.17 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/pin-project-lite/0.2.17) | [Apache-2.0 OR MIT](https://docs.rs/crate/pin-project-lite/0.2.17/source/Cargo.toml) |
| pkcs1 | 0.7.5 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/pkcs1/0.7.5) | [Apache-2.0 OR MIT](https://docs.rs/crate/pkcs1/0.7.5/source/Cargo.toml) |
| pkcs8 | 0.10.2 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/pkcs8/0.10.2) | [Apache-2.0 OR MIT](https://docs.rs/crate/pkcs8/0.10.2/source/Cargo.toml) |
| plist-macro | 0.1.6 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/plist-macro/0.1.6) | [MIT](https://docs.rs/crate/plist-macro/0.1.6/source/Cargo.toml) |
| poly1305 | 0.8.0 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/poly1305/0.8.0) | [Apache-2.0 OR MIT](https://docs.rs/crate/poly1305/0.8.0/source/Cargo.toml) |
| powerfmt | 0.2.0 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/powerfmt/0.2.0) | [MIT OR Apache-2.0](https://docs.rs/crate/powerfmt/0.2.0/source/Cargo.toml) |
| ppv-lite86 | 0.2.21 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/ppv-lite86/0.2.21) | [MIT OR Apache-2.0](https://docs.rs/crate/ppv-lite86/0.2.21/source/Cargo.toml) |
| quick-xml | 0.41.0 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/quick-xml/0.41.0) | [MIT](https://docs.rs/crate/quick-xml/0.41.0/source/Cargo.toml) |
| rand | 0.8.7 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/rand/0.8.7) | [MIT OR Apache-2.0](https://docs.rs/crate/rand/0.8.7/source/Cargo.toml) |
| rand | 0.9.5 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/rand/0.9.5) | [MIT OR Apache-2.0](https://docs.rs/crate/rand/0.9.5/source/Cargo.toml) |
| rand | 0.10.2 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/rand/0.10.2) | [MIT OR Apache-2.0](https://docs.rs/crate/rand/0.10.2/source/Cargo.toml) |
| rand_chacha | 0.3.1 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/rand_chacha/0.3.1) | [MIT OR Apache-2.0](https://docs.rs/crate/rand_chacha/0.3.1/source/Cargo.toml) |
| rand_chacha | 0.9.0 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/rand_chacha/0.9.0) | [MIT OR Apache-2.0](https://docs.rs/crate/rand_chacha/0.9.0/source/Cargo.toml) |
| rand_core | 0.6.4 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/rand_core/0.6.4) | [MIT OR Apache-2.0](https://docs.rs/crate/rand_core/0.6.4/source/Cargo.toml) |
| rand_core | 0.9.5 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/rand_core/0.9.5) | [MIT OR Apache-2.0](https://docs.rs/crate/rand_core/0.9.5/source/Cargo.toml) |
| rand_core | 0.10.1 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/rand_core/0.10.1) | [MIT OR Apache-2.0](https://docs.rs/crate/rand_core/0.10.1/source/Cargo.toml) |
| ring | 0.17.14 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/ring/0.17.14) | [Apache-2.0 AND ISC](https://docs.rs/crate/ring/0.17.14/source/Cargo.toml) |
| rsa | 0.9.10 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/rsa/0.9.10) | [MIT OR Apache-2.0](https://docs.rs/crate/rsa/0.9.10/source/Cargo.toml) |
| rustls | 0.23.42 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/rustls/0.23.42) | [Apache-2.0 OR ISC OR MIT](https://docs.rs/crate/rustls/0.23.42/source/Cargo.toml) |
| rustls-pki-types | 1.15.0 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/rustls-pki-types/1.15.0) | [MIT OR Apache-2.0](https://docs.rs/crate/rustls-pki-types/1.15.0/source/Cargo.toml) |
| rustls-webpki | 0.103.13 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/rustls-webpki/0.103.13) | [ISC](https://docs.rs/crate/rustls-webpki/0.103.13/source/Cargo.toml) |
| serde_core | 1.0.229 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/serde_core/1.0.229) | [MIT OR Apache-2.0](https://docs.rs/crate/serde_core/1.0.229/source/Cargo.toml) |
| sha1 | 0.10.7 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/sha1/0.10.7) | [MIT OR Apache-2.0](https://docs.rs/crate/sha1/0.10.7/source/Cargo.toml) |
| sha2 | 0.10.9 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/sha2/0.10.9) | [MIT OR Apache-2.0](https://docs.rs/crate/sha2/0.10.9/source/Cargo.toml) |
| signature | 2.2.0 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/signature/2.2.0) | [Apache-2.0 OR MIT](https://docs.rs/crate/signature/2.2.0/source/Cargo.toml) |
| simd-adler32 | 0.3.10 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/simd-adler32/0.3.10) | [MIT](https://docs.rs/crate/simd-adler32/0.3.10/source/Cargo.toml) |
| siphasher | 1.0.3 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/siphasher/1.0.3) | [MIT/Apache-2.0](https://docs.rs/crate/siphasher/1.0.3/source/Cargo.toml) |
| slab | 0.4.12 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/slab/0.4.12) | [MIT](https://docs.rs/crate/slab/0.4.12/source/Cargo.toml) |
| smallvec | 1.15.2 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/smallvec/1.15.2) | [MIT OR Apache-2.0](https://docs.rs/crate/smallvec/1.15.2/source/Cargo.toml) |
| spin | 0.9.9 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/spin/0.9.9) | [MIT](https://docs.rs/crate/spin/0.9.9/source/Cargo.toml) |
| spki | 0.7.3 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/spki/0.7.3) | [Apache-2.0 OR MIT](https://docs.rs/crate/spki/0.7.3/source/Cargo.toml) |
| subtle | 2.6.1 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/subtle/2.6.1) | [BSD-3-Clause](https://docs.rs/crate/subtle/2.6.1/source/Cargo.toml) |
| thiserror | 2.0.19 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/thiserror/2.0.19) | [MIT OR Apache-2.0](https://docs.rs/crate/thiserror/2.0.19/source/Cargo.toml) |
| time | 0.3.54 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/time/0.3.54) | [MIT OR Apache-2.0](https://docs.rs/crate/time/0.3.54/source/Cargo.toml) |
| time-core | 0.1.9 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/time-core/0.1.9) | [MIT OR Apache-2.0](https://docs.rs/crate/time-core/0.1.9/source/Cargo.toml) |
| tokio-rustls | 0.26.4 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/tokio-rustls/0.26.4) | [MIT OR Apache-2.0](https://docs.rs/crate/tokio-rustls/0.26.4/source/Cargo.toml) |
| tracing | 0.1.44 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/tracing/0.1.44) | [MIT](https://docs.rs/crate/tracing/0.1.44/source/Cargo.toml) |
| tracing-core | 0.1.36 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/tracing-core/0.1.36) | [MIT](https://docs.rs/crate/tracing-core/0.1.36/source/Cargo.toml) |
| typenum | 1.20.1 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/typenum/1.20.1) | [MIT OR Apache-2.0](https://docs.rs/crate/typenum/1.20.1/source/Cargo.toml) |
| universal-hash | 0.5.1 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/universal-hash/0.5.1) | [MIT OR Apache-2.0](https://docs.rs/crate/universal-hash/0.5.1/source/Cargo.toml) |
| untrusted | 0.9.0 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/untrusted/0.9.0) | [ISC](https://docs.rs/crate/untrusted/0.9.0/source/Cargo.toml) |
| web-time | 1.1.0 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/web-time/1.1.0) | [MIT OR Apache-2.0](https://docs.rs/crate/web-time/1.1.0/source/Cargo.toml) |
| x25519-dalek | 2.0.1 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/x25519-dalek/2.0.1) | [BSD-3-Clause](https://docs.rs/crate/x25519-dalek/2.0.1/source/Cargo.toml) |
| zerocopy | 0.8.55 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/zerocopy/0.8.55) | [BSD-2-Clause OR Apache-2.0 OR MIT](https://docs.rs/crate/zerocopy/0.8.55/source/Cargo.toml) |
| zmij | 1.0.23 | 传递依赖，静态库含对象 | [crates.io](https://crates.io/crates/zmij/1.0.23) | [MIT](https://docs.rs/crate/zmij/1.0.23/source/Cargo.toml) |

</details>

<details>
<summary>宿主工具与构建依赖（19 项）</summary>

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| async-stream-impl | 0.3.6 | 宿主编译或宏依赖 | [crates.io](https://crates.io/crates/async-stream-impl/0.3.6) | [MIT](https://docs.rs/crate/async-stream-impl/0.3.6/source/Cargo.toml) |
| autocfg | 1.5.1 | 宿主编译或宏依赖 | [crates.io](https://crates.io/crates/autocfg/1.5.1) | [Apache-2.0 OR MIT](https://docs.rs/crate/autocfg/1.5.1/source/Cargo.toml) |
| cc | 1.3.0 | 宿主编译或宏依赖 | [crates.io](https://crates.io/crates/cc/1.3.0) | [MIT OR Apache-2.0](https://docs.rs/crate/cc/1.3.0/source/Cargo.toml) |
| find-msvc-tools | 0.1.9 | 宿主编译或宏依赖 | [crates.io](https://crates.io/crates/find-msvc-tools/0.1.9) | [MIT OR Apache-2.0](https://docs.rs/crate/find-msvc-tools/0.1.9/source/Cargo.toml) |
| futures-macro | 0.3.33 | 宿主编译或宏依赖 | [crates.io](https://crates.io/crates/futures-macro/0.3.33) | [MIT OR Apache-2.0](https://docs.rs/crate/futures-macro/0.3.33/source/Cargo.toml) |
| proc-macro2 | 1.0.107 | 宿主编译或宏依赖 | [crates.io](https://crates.io/crates/proc-macro2/1.0.107) | [MIT OR Apache-2.0](https://docs.rs/crate/proc-macro2/1.0.107/source/Cargo.toml) |
| quote | 1.0.47 | 宿主编译或宏依赖 | [crates.io](https://crates.io/crates/quote/1.0.47) | [MIT OR Apache-2.0](https://docs.rs/crate/quote/1.0.47/source/Cargo.toml) |
| rustc_version | 0.4.1 | 宿主编译或宏依赖 | [crates.io](https://crates.io/crates/rustc_version/0.4.1) | [MIT OR Apache-2.0](https://docs.rs/crate/rustc_version/0.4.1/source/Cargo.toml) |
| semver | 1.0.28 | 宿主编译或宏依赖 | [crates.io](https://crates.io/crates/semver/1.0.28) | [MIT OR Apache-2.0](https://docs.rs/crate/semver/1.0.28/source/Cargo.toml) |
| serde_derive | 1.0.229 | 宿主编译或宏依赖 | [crates.io](https://crates.io/crates/serde_derive/1.0.229) | [MIT OR Apache-2.0](https://docs.rs/crate/serde_derive/1.0.229/source/Cargo.toml) |
| shlex | 2.0.1 | 宿主编译或宏依赖 | [crates.io](https://crates.io/crates/shlex/2.0.1) | [MIT OR Apache-2.0](https://docs.rs/crate/shlex/2.0.1/source/Cargo.toml) |
| syn | 2.0.119 | 宿主编译或宏依赖 | [crates.io](https://crates.io/crates/syn/2.0.119) | [MIT OR Apache-2.0](https://docs.rs/crate/syn/2.0.119/source/Cargo.toml) |
| syn | 3.0.3 | 宿主编译或宏依赖 | [crates.io](https://crates.io/crates/syn/3.0.3) | [MIT OR Apache-2.0](https://docs.rs/crate/syn/3.0.3/source/Cargo.toml) |
| thiserror-impl | 2.0.19 | 宿主编译或宏依赖 | [crates.io](https://crates.io/crates/thiserror-impl/2.0.19) | [MIT OR Apache-2.0](https://docs.rs/crate/thiserror-impl/2.0.19/source/Cargo.toml) |
| tokio-macros | 2.7.1 | 宿主编译或宏依赖 | [crates.io](https://crates.io/crates/tokio-macros/2.7.1) | [MIT](https://docs.rs/crate/tokio-macros/2.7.1/source/Cargo.toml) |
| tracing-attributes | 0.1.31 | 宿主编译或宏依赖 | [crates.io](https://crates.io/crates/tracing-attributes/0.1.31) | [MIT](https://docs.rs/crate/tracing-attributes/0.1.31/source/Cargo.toml) |
| unicode-ident | 1.0.24 | 宿主编译或宏依赖 | [crates.io](https://crates.io/crates/unicode-ident/1.0.24) | [(MIT OR Apache-2.0) AND Unicode-3.0](https://docs.rs/crate/unicode-ident/1.0.24/source/Cargo.toml) |
| version_check | 0.9.5 | 宿主编译或宏依赖 | [crates.io](https://crates.io/crates/version_check/0.9.5) | [MIT/Apache-2.0](https://docs.rs/crate/version_check/0.9.5/source/Cargo.toml) |
| zeroize_derive | 1.5.0 | 宿主编译或宏依赖 | [crates.io](https://crates.io/crates/zeroize_derive/1.5.0) | [Apache-2.0 OR MIT](https://docs.rs/crate/zeroize_derive/1.5.0/source/Cargo.toml) |

</details>

<details>
<summary>锁文件的其他条目（38 项）</summary>

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| bitflags | 2.13.1 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/bitflags/2.13.1) | [MIT OR Apache-2.0](https://docs.rs/crate/bitflags/2.13.1/source/Cargo.toml) |
| bumpalo | 3.20.3 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/bumpalo/3.20.3) | [MIT OR Apache-2.0](https://docs.rs/crate/bumpalo/3.20.3/source/Cargo.toml) |
| cpufeatures | 0.3.0 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/cpufeatures/0.3.0) | [MIT OR Apache-2.0](https://docs.rs/crate/cpufeatures/0.3.0/source/Cargo.toml) |
| curve25519-dalek-derive | 0.1.1 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/curve25519-dalek-derive/0.1.1) | [MIT/Apache-2.0](https://docs.rs/crate/curve25519-dalek-derive/0.1.1/source/Cargo.toml) |
| fiat-crypto | 0.2.9 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/fiat-crypto/0.2.9) | [MIT OR Apache-2.0 OR BSD-1-Clause](https://docs.rs/crate/fiat-crypto/0.2.9/source/Cargo.toml) |
| js-sys | 0.3.103 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/js-sys/0.3.103) | [MIT OR Apache-2.0](https://docs.rs/crate/js-sys/0.3.103/source/Cargo.toml) |
| lock_api | 0.4.14 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/lock_api/0.4.14) | [MIT OR Apache-2.0](https://docs.rs/crate/lock_api/0.4.14/source/Cargo.toml) |
| parking_lot | 0.12.5 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/parking_lot/0.12.5) | [MIT OR Apache-2.0](https://docs.rs/crate/parking_lot/0.12.5/source/Cargo.toml) |
| parking_lot_core | 0.9.12 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/parking_lot_core/0.9.12) | [MIT OR Apache-2.0](https://docs.rs/crate/parking_lot_core/0.9.12/source/Cargo.toml) |
| pin-utils | 0.1.0 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/pin-utils/0.1.0) | [MIT OR Apache-2.0](https://docs.rs/crate/pin-utils/0.1.0/source/Cargo.toml) |
| r-efi | 5.3.0 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/r-efi/5.3.0) | [MIT OR Apache-2.0 OR LGPL-2.1-or-later](https://docs.rs/crate/r-efi/5.3.0/source/Cargo.toml) |
| r-efi | 6.0.0 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/r-efi/6.0.0) | [MIT OR Apache-2.0 OR LGPL-2.1-or-later](https://docs.rs/crate/r-efi/6.0.0/source/Cargo.toml) |
| redox_syscall | 0.5.18 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/redox_syscall/0.5.18) | [MIT](https://docs.rs/crate/redox_syscall/0.5.18/source/Cargo.toml) |
| rustversion | 1.0.23 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/rustversion/1.0.23) | [MIT OR Apache-2.0](https://docs.rs/crate/rustversion/1.0.23/source/Cargo.toml) |
| scopeguard | 1.2.0 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/scopeguard/1.2.0) | [MIT OR Apache-2.0](https://docs.rs/crate/scopeguard/1.2.0/source/Cargo.toml) |
| time-macros | 0.2.32 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/time-macros/0.2.32) | [MIT OR Apache-2.0](https://docs.rs/crate/time-macros/0.2.32/source/Cargo.toml) |
| wasi | 0.11.1+wasi-snapshot-preview1 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/wasi/0.11.1+wasi-snapshot-preview1) | [Apache-2.0 WITH LLVM-exception OR Apache-2.0 OR MIT](https://docs.rs/crate/wasi/0.11.1+wasi-snapshot-preview1/source/Cargo.toml) |
| wasip2 | 1.0.4+wasi-0.2.12 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/wasip2/1.0.4+wasi-0.2.12) | [Apache-2.0 WITH LLVM-exception OR Apache-2.0 OR MIT](https://docs.rs/crate/wasip2/1.0.4+wasi-0.2.12/source/Cargo.toml) |
| wasm-bindgen | 0.2.126 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/wasm-bindgen/0.2.126) | [MIT OR Apache-2.0](https://docs.rs/crate/wasm-bindgen/0.2.126/source/Cargo.toml) |
| wasm-bindgen-futures | 0.4.76 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/wasm-bindgen-futures/0.4.76) | [MIT OR Apache-2.0](https://docs.rs/crate/wasm-bindgen-futures/0.4.76/source/Cargo.toml) |
| wasm-bindgen-macro | 0.2.126 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/wasm-bindgen-macro/0.2.126) | [MIT OR Apache-2.0](https://docs.rs/crate/wasm-bindgen-macro/0.2.126/source/Cargo.toml) |
| wasm-bindgen-macro-support | 0.2.126 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/wasm-bindgen-macro-support/0.2.126) | [MIT OR Apache-2.0](https://docs.rs/crate/wasm-bindgen-macro-support/0.2.126/source/Cargo.toml) |
| wasm-bindgen-shared | 0.2.126 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/wasm-bindgen-shared/0.2.126) | [MIT OR Apache-2.0](https://docs.rs/crate/wasm-bindgen-shared/0.2.126/source/Cargo.toml) |
| wasmtimer | 0.4.3 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/wasmtimer/0.4.3) | [MIT](https://docs.rs/crate/wasmtimer/0.4.3/source/Cargo.toml) |
| windows-link | 0.2.1 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/windows-link/0.2.1) | [MIT OR Apache-2.0](https://docs.rs/crate/windows-link/0.2.1/source/Cargo.toml) |
| windows-sys | 0.52.0 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/windows-sys/0.52.0) | [MIT OR Apache-2.0](https://docs.rs/crate/windows-sys/0.52.0/source/Cargo.toml) |
| windows-sys | 0.61.2 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/windows-sys/0.61.2) | [MIT OR Apache-2.0](https://docs.rs/crate/windows-sys/0.61.2/source/Cargo.toml) |
| windows-targets | 0.52.6 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/windows-targets/0.52.6) | [MIT OR Apache-2.0](https://docs.rs/crate/windows-targets/0.52.6/source/Cargo.toml) |
| windows_aarch64_gnullvm | 0.52.6 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/windows_aarch64_gnullvm/0.52.6) | [MIT OR Apache-2.0](https://docs.rs/crate/windows_aarch64_gnullvm/0.52.6/source/Cargo.toml) |
| windows_aarch64_msvc | 0.52.6 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/windows_aarch64_msvc/0.52.6) | [MIT OR Apache-2.0](https://docs.rs/crate/windows_aarch64_msvc/0.52.6/source/Cargo.toml) |
| windows_i686_gnu | 0.52.6 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/windows_i686_gnu/0.52.6) | [MIT OR Apache-2.0](https://docs.rs/crate/windows_i686_gnu/0.52.6/source/Cargo.toml) |
| windows_i686_gnullvm | 0.52.6 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/windows_i686_gnullvm/0.52.6) | [MIT OR Apache-2.0](https://docs.rs/crate/windows_i686_gnullvm/0.52.6/source/Cargo.toml) |
| windows_i686_msvc | 0.52.6 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/windows_i686_msvc/0.52.6) | [MIT OR Apache-2.0](https://docs.rs/crate/windows_i686_msvc/0.52.6/source/Cargo.toml) |
| windows_x86_64_gnu | 0.52.6 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/windows_x86_64_gnu/0.52.6) | [MIT OR Apache-2.0](https://docs.rs/crate/windows_x86_64_gnu/0.52.6/source/Cargo.toml) |
| windows_x86_64_gnullvm | 0.52.6 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/windows_x86_64_gnullvm/0.52.6) | [MIT OR Apache-2.0](https://docs.rs/crate/windows_x86_64_gnullvm/0.52.6/source/Cargo.toml) |
| windows_x86_64_msvc | 0.52.6 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/windows_x86_64_msvc/0.52.6) | [MIT OR Apache-2.0](https://docs.rs/crate/windows_x86_64_msvc/0.52.6/source/Cargo.toml) |
| wit-bindgen | 0.57.1 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/wit-bindgen/0.57.1) | [Apache-2.0 WITH LLVM-exception OR Apache-2.0 OR MIT](https://docs.rs/crate/wit-bindgen/0.57.1/source/Cargo.toml) |
| zerocopy-derive | 0.8.55 | 仅锁定，未证实编译或链接 | [crates.io](https://crates.io/crates/zerocopy-derive/0.8.55) | [BSD-2-Clause OR Apache-2.0 OR MIT](https://docs.rs/crate/zerocopy-derive/0.8.55/source/Cargo.toml) |

</details>

Rust 标准库还会引入锁文件以外的组件。下表按同一静态库中的对象名列出来源，独立 crate 版本以工具链源码为准。

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| Rust 标准库和运行支持 | 1.95.0 | std、core、alloc、unwind、panic_unwind、std_detect、compiler_builtins、rustc_std_workspace_alloc、rustc_std_workspace_core | [上游](https://github.com/rust-lang/rust/tree/1.95.0/library) | [Rust 许可目录](https://github.com/rust-lang/rust/tree/1.95.0/LICENSES) |
| Rust 标准库附带库 | 随 1.95.0 | addr2line 0.25.1、adler2 2.0.1、cfg-if 1.0.4、gimli 0.32.3、hashbrown 0.16.1、libc 0.2.178、memchr 2.7.6、miniz_oxide 0.8.9、object 0.37.3、rustc-demangle 0.1.27 | [上游](https://github.com/rust-lang/rust/blob/1.95.0/library/Cargo.lock) | [工具链声明](https://github.com/rust-lang/rust/tree/1.95.0/LICENSES) |
| ring 的 C 与汇编来源 | 0.17.14 | 随 ring 编入的原生对象，含 BoringSSL 来源 | [上游](https://docs.rs/crate/ring/0.17.14/source/) | [LICENSE](https://docs.rs/crate/ring/0.17.14/source/LICENSE) · [BoringSSL](https://docs.rs/crate/ring/0.17.14/source/LICENSE-BoringSSL) · [其他](https://docs.rs/crate/ring/0.17.14/source/LICENSE-other-bits) |

### 语音资源

[VoiceFiles.swift](https://github.com/anandx/skydive-ios/blob/42217f274467e1bb375b81fd816a3a921d20c469/Voice/Sources/SkyVoice/VoiceFiles.swift) 为 29 个下载文件逐一记录大小和摘要。随包的两份 G2P 资源另由 [原生输入清单](xtool/skyphone.py) 指定。

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| LuxTtsG2pResources | FluidAudio 0.18.8 | 随原生版提供 luxtts_en_us_lexicon.tsv.zz 和 luxtts_en_us_g2p_aux.json | [上游](https://github.com/FluidInference/FluidAudio/tree/7e73ea3099706a21cf06e478c4440d1e9cdd0830/Sources/LuxTtsG2pResources) | [FluidAudio 声明](Notices/SkyPhone/SkyVoice.txt) |
| Paradee-8M Core ML | v1.3 · a1e13250e9ef86f8dbd0c411d8e4c7b49e452651 | 按需下载 G2P、文本与声学模型等 17 个文件 | [上游](https://huggingface.co/FluidInference/paradee-8m-coreml/tree/a1e13250e9ef86f8dbd0c411d8e4c7b49e452651) | [Apache-2.0 与蒸馏、转换来源](Notices/SkyPhone/SkyVoice.txt) |
| Kokoro-82M Core ML | 2a6fab11d9a58509115c37b56a82a1b3357893b9 | 按需下载 G2P 编解码、词表和缓存共 12 个文件，Kokoro 另为蒸馏来源 | [上游](https://huggingface.co/FluidInference/kokoro-82m-coreml/tree/2a6fab11d9a58509115c37b56a82a1b3357893b9) | [语音声明](Notices/SkyPhone/SkyVoice.txt) |
| misaki | 词表随上列资源，独立修订未载明 | 英语词表来源 | [上游](https://github.com/hexgrad/misaki) | [Apache-2.0](Notices/SkyPhone/SkyVoice.txt) |

上游 [THIRD_PARTY_NOTICES.md](Notices/SkyPhone/THIRD_PARTY_NOTICES.md) 涵盖完整参考工程。未将其 WebRTC、Mixpanel和额外设备设置计入 Sauger。FluidAudio 声明中的 VBx 属于 Diarizer 条件代码，本配置只启用 TTS，未计入 VBx 或 NeMo 运行库。

本地个人构建的应用内悬浮球采用 [skydive-ios 42217f27](https://github.com/anandx/skydive-ios/tree/42217f274467e1bb375b81fd816a3a921d20c469/Examples) 的 SkydiveBloom、SkydiveGlass 与 SkydiveEmblem 代码，修改范围见[改编说明](Notices/SkyPhone/SAUGER.md)。代码遵循 [Apache-2.0](Notices/SkyPhone/LICENSE) 并保留[署名](Notices/SkyPhone/NOTICE)。SkydiveHero.png 和 SkydiveMark 的图形来自 ChatGPT macOS 应用中的 Skydive。上游[第三方声明](Notices/SkyPhone/THIRD_PARTY_NOTICES.md)明确排除对第三方美术和商标的授权。此处仅用于个人本机构建，未经相应授权不得随包公开分发。

上游完整项目另列出 webpki-roots 的许可，见[许可原文](Notices/SkyPhone/Licenses/webpki-roots-CDLA.txt)。该声明本身不能证明 Sauger 的构建使用了这一组件。

## 系统库

依据 [SwiftPM 清单](Package.swift)、[Xcode 链接设置](Sauger.xcconfig)、[xtool 模板](xtool/Package.swift.in)、[设备桥接](Sources/DeviceShell)、[扩展](LiveProcess)、[助手](xtool/skyphone.py) 及 Swift import 汇总。系统实现由目标平台提供，SDK 版本不等于运行设备的库版本。

<details>
<summary>系统链接、框架导入和测试平台（16 项）</summary>

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| SQLite / SQLite3 | SDK 或系统版本，未独立锁定 | 本机数据库及 LinuxRunner 文件元数据，链接 sqlite3 | [上游](https://sqlite.org/) | [SQLite 声明](https://sqlite.org/copyright.html) |
| zlib | 系统版本 | ZIP、gzip 和 Git 压缩，链接 z | [上游](https://zlib.net/) | [zlib 许可](https://zlib.net/zlib_license.html) |
| iconv、resolv、dnssd | 系统版本 | Git 编码转换、域名解析和服务发现 | [上游](https://developer.apple.com/documentation/) | Apple SDK 和系统随附声明 |
| libSystem、Darwin、libobjc、libdispatch、libm | 系统版本 | C 运行时、POSIX、数学、Mach、dyld、线程、调度和 Objective-C 运行时 | [上游](https://opensource.apple.com/) | 系统随附声明 |
| libc++、Accelerate | 系统版本，原生助手 SDK 27.3 | NodeMobile 和 CoreCompiler 链接 libc++，原生助手的 C++ 包装与数值运算另显式链接两库 | [libc++](https://libcxx.llvm.org/) · [Accelerate](https://developer.apple.com/documentation/accelerate) | [LLVM](https://llvm.org/LICENSE.txt) 与 Apple SDK 声明 |
| Foundation、CoreFoundation、Combine、Observation、os、Dispatch | 随平台 | 数据、系统接口、状态与日志 | [上游](https://developer.apple.com/documentation/foundation) | Apple SDK 声明 |
| UIKit、SwiftUI、Charts、CoreTransferable、UniformTypeIdentifiers | 随平台 | 工作区、图表、文件交互与分享 | [上游](https://developer.apple.com/documentation/swiftui) | Apple SDK 声明 |
| Security、CryptoKit、CommonCrypto、Compression | 随平台 | 钥匙串、摘要、数据保护和压缩 | [上游](https://developer.apple.com/documentation/security) | Apple SDK 声明 |
| Network、SystemConfiguration | 随平台 | 网络状态与通信，原生助手只验证用户已开启的外部本机回环 | [上游](https://developer.apple.com/documentation/network) | Apple SDK 声明 |
| WebKit、JavaScriptCore | 随平台 | 网页预览和 SFC 编译入口 | [上游](https://webkit.org/) | [WebKit 许可](https://webkit.org/licensing-webkit/) 与 Apple SDK 声明 |
| PDFKit、PhotosUI、ImageIO、CoreImage、CoreGraphics | 随平台 | 文档、照片、图像编解码和处理 | [上游](https://developer.apple.com/documentation/) | Apple SDK 声明 |
| AVFAudio、AVFoundation、Speech、CoreMedia、CoreVideo、VideoToolbox、CoreML | 随平台 | 语音、媒体帧、设备媒体与本机推理，部分来自原生助手依赖 | [上游](https://developer.apple.com/documentation/avfoundation) | Apple SDK 声明 |
| CoreAI、NaturalLanguage、Metal、AudioToolbox、CoreAudio、CoreMIDI、QuartzCore、IOSurface、Vision | 原生助手 SDK 27.3 | 设备模块目标文件中的自动链接记录，未认定所有框架 API 在运行时均被调用 | [Apple](https://developer.apple.com/documentation/) | Apple SDK 声明 |
| ScreenCaptureKit | iOS 27 功能 | 系统共享画面，受 SDK 和运行时条件限制 | [上游](https://developer.apple.com/documentation/screencapturekit) | Apple SDK 声明 |
| ActivityKit、WidgetKit、AppIntents、UserNotifications、BackgroundTasks | 随平台 | 实时活动、系统操作、通知和后台任务 | [上游](https://developer.apple.com/documentation/activitykit) | Apple SDK 声明 |
| FoundationNetworking、Glibc、WinSDK、XCTest | 随宿主 | 跨平台条件导入或测试，Linux 测试可另链 sqlite3、z、m | [Foundation](https://github.com/swiftlang/swift-corelibs-foundation) · [glibc](https://www.gnu.org/software/libc/) · [Windows SDK](https://developer.microsoft.com/windows/downloads/windows-sdk/) · [XCTest](https://github.com/swiftlang/swift-corelibs-xctest) | 各平台和工具链声明 |

</details>

## 来源参考和素材

| 项目或库 | 版本或固定修订 | 用途与引入方式 | 上游链接 | 许可或声明来源 |
| --- | --- | --- | --- | --- |
| Orca | 235ed560e75b2806086421047dcf685b413a5a39 | 工作区设计参考，[Bot 模板](Sources/SaugerCore/BotTemplates.swift)、[头像标识与配色](Sources/SaugerCore/BotAvatar.swift) 和 [20 张 WebP](App/BotMascots) | [上游](https://github.com/stablyai/orca/tree/235ed560e75b2806086421047dcf685b413a5a39) | [MIT 与逐项来源](App/BotMascots/Orca-Bot-Assets-LICENSE.txt) |
| Lobe Icons | 源码指向 master，未固定修订 | 聊天图形使用 openai.svg 的矢量路径 | [上游](https://github.com/lobehub/lobe-icons/blob/master/packages/static-svg/icons/openai.svg) | [内嵌 MIT 声明](App/ChatArtwork.swift) |
| Mobile Dive | 1.0 (27) · 2c44d55 | SkyVoice 语音回复代码的上游来源 | [上游](https://github.com/PallavAg/mobile-dive/tree/2c44d55) | [Apache-2.0 与改编声明](Notices/SkyPhone/NOTICE) |
| DyldDeNeuralyzer | 经 LiveContainer e852c648，独立修订未载明 | 容器移植文件的历史参考 | [LiveContainer 来源](https://github.com/LiveContainer/LiveContainer/tree/e852c6481882be5454e22e22cb58dfbb13cfa7ef) | [移植说明](Notices/LiveContainer/README.txt)，未单独确认原项目许可 |
