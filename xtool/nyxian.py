"""Prepare allowlisted compiler components only. No SDK, IDE code or app services."""
import hashlib
import io
from pathlib import Path
import shutil
import subprocess
import tarfile
import zipfile

NX = "0c61cfb57ee3d85d96a7102132db4268bcaa1db3"
LLVM = "c2becf9cd633094221cbc37c487117344c8c8aae"
SWIFT = "swift-6.3.3-RELEASE"
RELEASE = "Nyxian-0.11.4.ipa"
HEADERS = "Nyxian-0.11.4.tgz"
CRT_SOURCE = "compiler-rt-21.1.8.src.tar.xz"
RAW = "https://raw.githubusercontent.com/"
TAR = "https://codeload.github.com/emexlab/Nyxian/tar.gz/"
LICENSES = {
    "LLVM-On-iOS.txt": (f"emexlab/LLVM-On-iOS/{LLVM}/LICENSE",
                        "368849b60553bdf3ec6f6cdcac3a3e992be7917e3b6f075ab442bd3f74298716"),
    "swift-LICENSE.txt": (f"swiftlang/swift/{SWIFT}/LICENSE.txt",
                          "770af8291f708538d8ff885a0bbc4e045cd700531741c4f99528d435c14d7f55"),
    "swift-syntax-LICENSE.txt": (f"swiftlang/swift-syntax/{SWIFT}/LICENSE.txt",
                                 "770af8291f708538d8ff885a0bbc4e045cd700531741c4f99528d435c14d7f55"),
    "APSL.txt": ("apple-oss-distributions/CF/dc54c6bb1c1e5e0b9486c1d26dd5bef110b20bf3/APPLE_LICENSE",
                 "212846e0145aa50fb3a5aef254a370311a93acf6c1e792e47e0068d64c8c3885"),
}
for name, digest in (
    ("llvm", "8d85c1057d742e597985c7d4e6320b015a9139385cff4cbae06ffc0ebe89afee"),
    ("clang", "ebcd9bbf783a73d05c53ba4d586b8d5813dcdf3bbec50265860ccc885e606f47"),
    ("lld", "f7891568956e34643eb6a0db1462db30820d40d7266e2a78063f2fe233ece5a0")
):
    LICENSES[f"llvm-project-{name}-LICENSE.TXT"] = (f"swiftlang/llvm-project/{SWIFT}/{name}/LICENSE.TXT", digest)

PINS = {
    RELEASE: ("https://github.com/emexlab/Nyxian/releases/download/0.11.4/Nyxian.ipa",
              "295fd286aa0ea56cde28a2c6a8a0a0d781c760243a9dad231b1129db9dc145d0"),
    HEADERS: (TAR + "refs/tags/0.11.4", "d5c0bce49c55eaa667f962d8cdae767683d208c39ca8c41c9358aaf7dbd0c63d"),
    CRT_SOURCE: ("https://github.com/llvm/llvm-project/releases/download/llvmorg-21.1.8/" + CRT_SOURCE,
                 "dd54ae21aee1780fac59445b51ebff601ad016b31ac3a7de3b21126fd3ccb229"),
    **{name: (RAW + path, sha) for name, (path, sha) in LICENSES.items()}
}
FRAMEWORKS = ("CoreCompiler", "MobileDevelopmentKit")
SUPPORT = ("BasicFormat", "CompilerPluginMessageHandling", "Diagnostics", "IDEUtils",
           "IfConfig", "LexicalLookup", "Operators", "Parser", "ParserDiagnostics",
           "Syntax", "SyntaxBuilder", "SyntaxMacroExpansion", "SyntaxMacros")
LIBS = {f"{name}.framework/{name}" for name in FRAMEWORKS} | {
    f"lib_CompilerSwift{name}.dylib" for name in SUPPORT}
NOTICES = set(LICENSES) | {"cmark.txt", "compiler-rt.txt", "MIT.txt", "CFRuntime.txt",
                           "Sources.txt"}
RESOURCE_PREFIXES = ("swift/clang/include/", "swift/shims/", "swift/apinotes/",
                     "swift/module.modulemap")
CRT = "lib/libclang_rt.ios.a"


def build_runtime(stage, sdk, archive, notices):
    # Build from LLVM sources. Never copy Apple's prebuilt runtime from Shared/lib.zip.
    work = stage / "compiler-rt"
    work.mkdir()
    with tarfile.open(archive, "r|xz") as tar:
        for entry in tar:
            name = entry.name.partition("/")[2]
            if not entry.isfile() or ".." in Path(name).parts or Path(name).is_absolute():
                continue
            if name == "LICENSE.TXT":
                (notices / "compiler-rt.txt").write_bytes(tar.extractfile(entry).read())
            elif name.startswith("lib/builtins/"):
                target = work / name
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(tar.extractfile(entry).read())
    src = work / "lib/builtins"
    # Darwin arm64 arithmetic, availability, TLS and atomic helpers.
    names = ("bswapdi2 bswapsi2 divdc3 divmodti4 divsc3 ffssi2 fixunssfti int_util "
             "muldc3 muloti4 mulsc3 os_version_check emutls atomic_flag_clear "
             "atomic_flag_clear_explicit atomic_flag_test_and_set atomic_flag_test_and_set_explicit "
             "atomic_signal_fence atomic_thread_fence cpu_model/aarch64 aarch64/fp_mode "
             "extendbfsf2 truncdfbf2 truncsfbf2").split()
    clang = ["clang", "-target", "arm64-apple-ios17.0", "-isysroot", sdk, "-Oz",
             "-fno-builtin", "-fvisibility=hidden", "-I.", "-c"]
    subprocess.run(clang + [name + ".c" for name in names], cwd=src, check=True)
    for op in ("cas", "swp", "ldadd", "ldclr", "ldeor", "ldset"):
        for size in (1, 2, 4, 8, 16) if op == "cas" else (1, 2, 4, 8):
            for model in range(1, 6):
                subprocess.run(clang + [f"-DL_{op}", f"-DSIZE={size}", f"-DMODEL={model}",
                                        "aarch64/lse.S", "-o", f"{op}{size}_{model}.o"], cwd=src, check=True)
    archive = stage / "nyxian/NativeToolchain" / CRT
    archive.parent.mkdir(parents=True)
    subprocess.run(["llvm-ar", "rcsD", archive, *sorted(src.glob("*.o"))], check=True)


def resources(root, archives):
    # Only text toolchain support files.
    # Exclude host binaries, plugins, SDKs, other CPUs and development metadata.
    with zipfile.ZipFile(archives["swift.zip"]) as swift, zipfile.ZipFile(archives["include.zip"]) as clang:
        for name in swift.namelist():
            if name.endswith("/") or not name.startswith(RESOURCE_PREFIXES):
                continue
            if ".." in Path(name).parts or "\\" in name:
                raise ValueError(name)
            data = swift.read(name)
            data.decode("utf8")
            if name.startswith("swift/clang/") and data != clang.read(name.removeprefix("swift/clang/")):
                raise ValueError("Inconsistent Clang resource " + name)
            dest = root / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(data)


def prepare(stage, sdk, fetch):
    native = stage / "xtool/native"
    inc = stage / "compiler-headers"
    fw = stage / "nyxian/Frameworks"
    notices = stage / "nyxian/Notices/Nyxian"
    notices.mkdir(parents=True)
    for name in LICENSES:
        shutil.copyfile(fetch(name), notices / name)
    shutil.copyfile(native / "cmark.txt", notices / "cmark.txt")
    build_runtime(stage, sdk, fetch(CRT_SOURCE), notices)
    support = {}

    # Only use headers matching the binary ABI. In particular CCJobCreate and
    # CCDriverCreateJobs have changed since this release.
    with tarfile.open(fetch(HEADERS), "r|gz") as archive:
        for entry in archive:
            parts = Path(entry.name).parts
            if entry.isfile() and parts[1:] in (("Shared", "swift.zip"), ("Shared", "include.zip")):
                support[parts[-1]] = io.BytesIO(archive.extractfile(entry).read())
            if (not entry.isfile() or len(parts) < 4 or parts[1] != "Frameworks"
                    or parts[2] not in FRAMEWORKS):
                continue
            if parts[-1].endswith(".h") and parts[-1] not in ("MobileDevelopmentKit.h", "CFRuntime.h"):
                data = archive.extractfile(entry).read()
                if b"MIT License" not in data:
                    raise ValueError(entry.name)
                dest = inc / parts[2] / parts[-1]
                dest.parent.mkdir(exist_ok=True, parents=True)
                dest.write_bytes(data)
            if parts[-1] in ("CCSwiftCompiler.cpp", "CFRuntime.h"):
                notice = "MIT.txt" if parts[-1].endswith(".cpp") else "CFRuntime.txt"
                data = archive.extractfile(entry).read()
                if notice == "CFRuntime.txt":
                    (inc / "CoreCompiler/CFRuntime.h").write_bytes(data)
                (notices / notice).write_bytes(data.split(b"\n#")[0] if notice == "MIT.txt" else data)
    resources(stage / "nyxian/NativeToolchain", support)
    (notices / "Sources.txt").write_text(
        f"CoreCompiler and MobileDevelopmentKit 0.11.4 (MIT) from https://github.com/emexlab/Nyxian/tree/{NX}/Frameworks\n"
        f"Apple CFRuntime.h source (APSL 2.0) included verbatim in CFRuntime.txt and available at\n"
        f"https://github.com/emexlab/Nyxian/blob/{NX}/Frameworks/CoreCompiler/CFRuntime.h\n"
        f"LLVM-On-iOS build scripts (MIT) https://github.com/emexlab/LLVM-On-iOS/tree/{LLVM}\n"
        f"LLVM, Clang, LLD, Swift, SwiftSyntax support libraries and headers: {SWIFT}, Apache 2.0 with exceptions.\n"
        "Swift copyright Apple Inc. and the Swift project authors. See also cmark.txt.\n"
        "Arm64 builtins compiled locally from LLVM compiler-rt 21.1.8 under Apache 2.0 with LLVM exceptions.\n")
    # Flatten the @rpath Swift compiler dylibs next to their two consumers.
    with zipfile.ZipFile(fetch(RELEASE)) as ipa:
        for name in sorted(LIBS | {f"{f}.framework/Info.plist" for f in FRAMEWORKS}):
            src = ("CoreCompiler.framework/Frameworks/" if name.endswith(".dylib") else "") + name
            dest = fw / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            with ipa.open("Payload/Nyxian.app/Frameworks/" + src) as source, dest.open("wb") as output:
                shutil.copyfileobj(source, output)
            if name in LIBS:
                binary = dest.read_bytes()
                if any(marker in binary for marker in
                       (b"NXPhaseEngine", b"NXProject", b"LindChain", b"engineWithProject:error:")):
                    raise ValueError("Unexpected IDE code in " + name)
                dest.chmod(0o755)
    subprocess.run(["clang", "-target", "arm64-apple-ios17.0", "-isysroot", sdk,
                    "-fobjc-arc", "-fblocks", "-Os", "-isystem", inc,
                    "-c", native / "NyxianBridge.m", "-o", stage / "NyxianBridge.o"], check=True)
    return dict(nx=NX, release="0.11.4", swift=SWIFT, llvm=LLVM, ipa=PINS[RELEASE][1],
                files={str(p.relative_to(stage / "nyxian")): hashlib.sha256(p.read_bytes()).hexdigest()
                       for p in sorted((stage / "nyxian").rglob("*")) if p.is_file()})


def linker_settings(stage):
    files = [stage / "NyxianBridge.o"]
    files.extend(stage / "nyxian/Frameworks" / (name + ".framework") / name for name in FRAMEWORKS)
    return "".join(f'.unsafeFlags(["-Xlinker", "{path}"]),\n' for path in files)
