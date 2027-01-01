"""Debug-only build. Requires the reviewed kit digest, unmodified native archive and offline regression success."""
import argparse
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import zipfile

from bundle import APP, EXT, BUNDLE_ID, DISTRIBUTION, EXECUTABLES, IPA, entry, resources
from compile_debug import ROOT, compile_targets, local_sdk, skyphone
from sources import HERE
from verify import MARKERS, require, verify


def record(report, audit, folder):
    app, tunnel = (audit["executables"][name] for name in (APP,EXT))
    guards = audit["evidence"]
    table = "\n".join(f'| {name} | {value["call"]} | {value["target"]} | {value["version"]} |'
                      for name, value in guards.items() if isinstance(value,dict))
    (folder/"Verification.md").write_text(f"""# SkyPhone Debug · 本机控制测试

仅限 iPhone 和 iPad，最低 iOS 或 iPadOS 27.0。单架构 arm64，iPhoneOS 27.3 SDK。
安装包未签名。主应用为 {BUNDLE_ID}，唯一扩展为 {BUNDLE_ID}.tunnel。

| 产物 | 字节 | SHA-256 |
| --- | ---: | --- |
| {IPA} | {audit["bytes"]:,} | {audit["sha256"]} |
| {APP} | {app["bytes"]:,} | {app["sha256"]} |
| {EXT} | {tunnel["bytes"]:,} | {tunnel["sha256"]} |

## 构建与检查

Ubuntu-xtool，{report["swift"]}。宿主与回环均使用 Debug 配置，实际 Swift 参数含
`-D DEBUG -assert-config Debug -Onone -g -debug-info-format=dwarf`。两个对象均有 DWARF，未剥离符号。
Symbols 目录的两份 dSYM 已比对 UUID、行表与源码名。完整命令、逐文件摘要见 build.json。
设备库为预编译输入，18 个 Swift 对象使用 -Osize，DeviceHub Rust 静态库使用 release。
kit.json 摘要为 {report["kit"]}。Rust 库摘要为 {report["kitFiles"][skyphone.BRIDGE]}。

全部 {audit["entries"]} 项 ZIP 路径、类型、执行权限、内容及 CRC 通过。
展开 {audit["expanded"]:,} 字节，非可执行文件 {audit["resources"]:,} 字节，仅有必要 plist、图标及许可说明。
两个 Mach-O 均无签名命令、私有框架、包外非系统依赖或额外搜索路径。无签名目录、描述文件或配对文件。
按精确文件清单、链接参数和符号检查，未带普通聊天界面、项目、Bot、Git、终端、Linux、Node、
编译器、模拟器、LiveProcess、活动扩展或第三方语音模型。仅带内置本机听写，未配置模型或密钥。
已核对首帧与输入就绪、配对、系统选屏、共享图复核、手势投递及显示诊断符号，详见 audit.json。
下表为宿主 SkyNativeDevice.begin 附近的直接调用和 ARM64 返回指令解码。

| 守卫 | 调用地址 | 目标地址 | 返回值 |
| --- | --- | --- | ---: |
{table}

新诊断包含 {", ".join(MARKERS)}。合成测试结果见 Regression.log，未连接真机、用户服务或读取个人配对资料。
本版设备库记录见 .build/sky011xt/display-check-v6.md，含内存传输与宿主状态机回归。
构建时重跑专用会话、图案核对、画面与授权、生产语音、回环、构建和 SDK 测试。
编译保留 canOpenURL、UIScreen 弃用和 ld64.lld 对 iOS 链接支持有限的警告。
测试不证明特定 iPad 的实际响应或后台可用时长。

## 安装和复测

使用各自匹配的标识和描述文件签署宿主与扩展。两份外置 entitlements 仅声明 packet-tunnel-provider，
需要实际开发者权限。改标识时保持扩展为宿主加 .tunnel。与正式版分开安装，不能依赖原钥匙串。
手动回环需要系统 VPN 同意，已有外部回环无需开启。停止助手不会断开回环，请单独关闭。
须满足本地网络、开发者模式、设备准备、配对等实际条件。请保持全屏，正向竖屏或 iPad 左右横屏。

先不配置模型。已有配对且缺少内屏活动和背光字段时，请选「仅自检本人设备画面」并确认。
在当前页面允许本次自检，等待全屏布局稳定。自检在前台比对两个随机图案，成功后立即断开。此时输入仍未就绪。
中途旋转、停止或离开前台会撤销检查。每个方向均须单独重新确认。
仅在普通连接能确认画面与输入就绪时，才可保持静止执行原有两帧复核并继续下列测试。
测试版只在内存中保存模型配置。确认本次共享及触控后，在系统选择器中共享本机完整屏幕。
语音需单独打开，由本机识别，停顿自动提交文字。发送指令时模型会收到共享画面，配对图仅供本机复核。
请关闭敏感内容，在低风险页面测试触控和切换应用。复测锁屏、中断、撤权与重启。
若失败，只需复制脱敏提示，请勿提供配对码、配对文件、密钥、原始截图或系统响应。
""")


def build(work, kit, checksum, rust, destination):
    require(not destination.exists(), "Output already exists. Nothing overwritten.")
    sdk = local_sdk.bundle_sdk(local_sdk.DEFAULT_BUNDLE)
    meta = skyphone.validate_kit(kit,sdk,ROOT)
    require(skyphone.sha(kit/"kit.json")==checksum, "Unreviewed kit")
    require(rust.resolve() != (kit/skyphone.BRIDGE).resolve() and
            skyphone.sha(rust)==meta["files"][skyphone.BRIDGE], "The final Rust output differs")
    raw = rust.read_bytes()
    require(all(x.encode() in raw for x in MARKERS), "Not the revised display library")
    checks = work / "Regression.log"
    with checks.open("w") as log:
        for test in ("xtool/skyphone_debug/test.py","xtool/test_skyphone.py","xtool/test_local_sdk.py"):
            subprocess.run(["python3","-B",ROOT/test],cwd=ROOT,stdout=log,stderr=subprocess.STDOUT,check=True)
    report = compile_targets(work,kit)
    report.update(kitFiles=meta["files"],sources=meta["sources"],entitlements=skyphone.signing_requirements(ROOT/"SkyPhone/Tunnel"),
                  scripts={str(p.relative_to(ROOT)):skyphone.sha(p) for p in sorted((ROOT/HERE).glob("*.py"))},
                  regression=skyphone.sha(checks))
    require(report["kit"] == checksum and skyphone.validate_kit(kit,sdk,ROOT)==meta, "Kit changed during build")
    products = work / "Debug-iphoneos"
    report["executables"] = {name:skyphone.sha(products/name) for name in (APP,EXT)}
    out = work / "Delivery"
    out.mkdir()
    for name in skyphone.SIGNING_FILES:
        shutil.copyfile(ROOT/"SkyPhone/Tunnel"/name,out/name)
    shutil.copyfile(checks,out/checks.name)
    (out/"build.json").write_text(json.dumps(report,indent=2,sort_keys=True)+"\n")
    with zipfile.ZipFile(out/IPA, "x") as archive:
        for path,data in sorted(resources(kit).items()):
            entry(archive,path,data)
        for path,name in EXECUTABLES.items():
            entry(archive,path,(products/name).read_bytes())
            shutil.copytree(products/(name+".dSYM"),out/"Symbols"/(name+".dSYM"))
    (out/(IPA+".sha256")).write_text(f"{skyphone.sha(out/IPA)}  {IPA}\n")
    audit = verify(out,kit)
    (out/"audit.json").write_text(json.dumps(audit,indent=2,sort_keys=True)+"\n")
    record(report,audit,out)
    # Exclusive directory creation. Never update an earlier build or a release directory.
    destination.parent.mkdir(parents=True,exist_ok=True)
    shutil.copytree(out,destination)
    require(verify(destination,kit)==audit,"Delivery changed")
    print(destination/IPA, audit["sha256"])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--kit",required=True,type=Path)
    parser.add_argument("--approved-kit-sha256",required=True)
    parser.add_argument("--rust-output",required=True,type=Path)
    parser.add_argument("--output",type=Path,default=DISTRIBUTION)
    args = parser.parse_args()
    work = Path(tempfile.mkdtemp(prefix="skyphone-debug-build-",dir="/var/tmp"))
    print("Isolated Debug workspace",work,flush=True)
    build(work,args.kit.resolve(),args.approved_kit_sha256,args.rust_output,args.output.resolve())
