"""Fetch verified compiler resources only. Never execute package scripts."""
from pathlib import Path
import hashlib
import io
import subprocess
import tarfile

root = Path(__file__).resolve().parents[1]
cache = root / ".vendor"
assets = root / "Engine" / "assets"
notices = cache / "engine-licenses"
assets.mkdir(parents=True, exist_ok=True)
notices.mkdir(parents=True, exist_ok=True)

def fetch(name, version, sha):
    file = cache / f"{name}-{version}.tgz"
    if not file.exists():
        url = f"https://registry.npmjs.org/@live-codes/{name}/-/{name}-{version}.tgz"
        subprocess.run(["curl", "-fsSL", "--retry", "3", "--max-time", "240", url, "-o", file], check=True)
    if hashlib.sha256(file.read_bytes()).hexdigest() != sha:
        raise ValueError(f"SHA-256 mismatch for {file}")
    package = tarfile.open(file)
    for item in ("LICENSE", "THIRD-PARTY-NOTICES.md"):
        if "package/" + item in package.getnames():
            (notices / f"{name}-{item}.txt").write_bytes(package.extractfile("package/" + item).read())
    return package

with fetch("wasm-rustc","0.1.0","fd80c81ec74ea3d1393a196c164a874be5471d5f4aaa6d1ac2d54e6702696625") as package:
    (assets / "miri.wasm").write_bytes(package.extractfile("package/bin/miri.opt.1718474653.wasm").read())
    with tarfile.open(assets / "rustlibs.tar.gz","w:gz",compresslevel=2) as out:
        for member in package:
            if member.isfile() and member.name.startswith("package/lib/rustlib/") and member.name.endswith((".rlib",".so")):
                data = package.extractfile(member).read()
                entry = tarfile.TarInfo("sysroot/" + member.name.removeprefix("package/"))
                entry.size = len(data)
                out.addfile(entry,io.BytesIO(data))

with fetch("swift-wasm","0.1.0","b1cce23311377901d09df9737b6e0f55293ee44313180b41113bfbf03764a437") as package:
    for file in ["swift-frontend.wasm.gz","swift-sysroot-core.tar.gz","wasm-ld.wasm.gz"]:
        (assets / file).write_bytes(package.extractfile("package/toolchain/" + file).read())

with fetch("clang-wasm","0.3.0","a6f2d6b79dd938c52f12b8daa2a08f71494445eba24accdcc2e06d2bd49e0ec3") as package:
    for source,target in [("bin/clang.wasm.gz","objc-clang.gz"),("bin/lld.wasm.gz","objc-lld.gz"),
                          ("bin/sysroot.tar.gz","objc-sys.tar.gz"),("objective-c/headers.json","objc-headers.json"),
                          ("objective-c/libobjc.a","objc-lib.a")]:
        (assets / target).write_bytes(package.extractfile("package/assets/" + source).read())
