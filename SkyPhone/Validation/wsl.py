"""Verify the iOS 27 source boundary on Ubuntu-xtool, without signing or packaging.

Requires an existing Swift Darwin SDK and Clang. Uses an isolated POSIX cache
for executable bits and Cargo. Does not install tools into the user's PATH.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import tomllib

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE.parent))
import prepare
import pairing_guard

RUST = "1.95.0"
MANIFEST = "821ff14e4c4a1cbe1e8915f35aff0a3fbbdf8d293ad48ab8f31e3b0440c581f9"
FLUID = "7e73ea3099706a21cf06e478c4440d1e9cdd0830"
DEVICE_HUB = "1fcdfb0a6799b62f05625d0cbb359bec57256b94"
APPLE = "aarch64-apple-ios"
LINUX = "x86_64-unknown-linux-gnu"


def run(*args, cwd=None):
    subprocess.run(args, cwd=cwd, check=True)


def checked_download(url, dest, expected):
    if not dest.exists():
        run("curl", "-fsSL", "--retry", "2", "--max-time", "300", url, "-o", dest)
    if hashlib.sha256(dest.read_bytes()).hexdigest() != expected:
        raise ValueError(f"Hash mismatch: {dest}")


def rust_tools(work):
    manifest = work / "rust.toml"
    checked_download(f"https://static.rust-lang.org/dist/channel-rust-{RUST}.toml", manifest, MANIFEST)
    packages = tomllib.loads(manifest.read_text())["pkg"]
    prefix = work / "toolchain"
    for name, target in [("rustc", LINUX), ("cargo", LINUX), ("rust-std", LINUX), ("rust-std", APPLE)]:
        package = packages[name]["target"][target]
        archive = work / package["xz_url"].split("/")[-1]
        checked_download(package["xz_url"], archive, package["xz_hash"])
        if not (prefix / "lib/rustlib" / APPLE / "lib").exists():
            run("tar", "xf", archive, cwd=work)
            run("bash", work / archive.name.removesuffix(".tar.xz") / "install.sh",
                f"--prefix={prefix}", "--disable-ldconfig", cwd=work)
    os.environ["PATH"] = str(prefix / "bin") + os.pathsep + os.environ["PATH"]
    for name in ("cargo", "rustc"):
        version = subprocess.check_output([prefix / "bin" / name, "-V"], text=True)
        if not version.startswith(f"{name} {RUST} "):
            raise ValueError(f"Unexpected tool version: {version}")


def checkout(path, url, rev, sparse=True):
    path.mkdir(parents=True, exist_ok=True)
    if not (path / ".git").is_dir():
        run("git", "init", "-q", cwd=path)
    if not (path / "Sources").is_dir():
        run("git", "fetch", "--depth=1", "--filter=blob:none", url, rev, cwd=path)
        if sparse:
            run("git", "sparse-checkout", "init", "--cone", cwd=path)
            run("git", "sparse-checkout", "set", "Sources", cwd=path)
        run("git", "checkout", "-q", "--detach", "FETCH_HEAD", cwd=path)
    if subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=path, text=True).strip() != rev:
        raise ValueError(f"Unexpected dependency revision in {path}")
    if sparse:
        run("git", "diff", "--exit-code", "HEAD", "--", "Sources", cwd=path)
    print(path.name, rev, flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--archive", type=Path, required=True)
    parser.add_argument("--work", type=Path, required=True, help="Dedicated Linux filesystem cache")
    parser.add_argument("--hub", type=Path, help="Reuse a verified bootstrap checkout")
    parser.add_argument("--xtool-output", type=Path, help="New directory for a complete arm64 iOS 27.3 xtool dependency kit")
    args = parser.parse_args()
    work = args.work.resolve()
    destination = args.xtool_output.resolve() if args.xtool_output else None
    if destination and destination.exists():
        parser.error("--xtool-output must be a new directory. Existing artifacts are never replaced.")
    work.mkdir(parents=True, exist_ok=True)
    out = Path(tempfile.mkdtemp(prefix="xtool-inputs-", dir=work)) if destination else ROOT / ".build/sky011/DeviceHubFFI"
    out.mkdir(parents=True, exist_ok=True)
    (work / "home").mkdir(parents=True, exist_ok=True)
    base = Path.home() / ".swiftpm/swift-sdks/darwin.artifactbundle/Developer"
    sdk = (base / "Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk").resolve(strict=True)
    os.environ.update(HOME=str(work / "home"), GIT_LFS_SKIP_SMUDGE="1", GIT_CONFIG_NOSYSTEM="1",
                      GIT_TERMINAL_PROMPT="0", CARGO_HOME=str(work / "cargo"), CARGO_TARGET_DIR=str(work / "target"),
                      CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER="/opt/swift/usr/bin/clang",
                      SDKROOT=str(sdk), IPHONEOS_DEPLOYMENT_TARGET="27.0",
                      CC_aarch64_apple_ios="/opt/swift/usr/bin/clang", AR_aarch64_apple_ios="/opt/swift/usr/bin/llvm-ar",
                      CFLAGS_aarch64_apple_ios=f"-target arm64-apple-ios27.0 -isysroot {sdk}")
    ref = work / "Adapted"
    prepare.extract(args.archive.read_bytes(), ref)
    hub = args.hub.resolve() if args.hub else ref / ".build/devicehub"
    checkout(hub, "https://github.com/JaviSoto/device-hub-ios.git", DEVICE_HUB, sparse=False)
    sys.path.insert(0, str(ref / "Scripts"))
    import bootstrap
    bootstrap.prepare_probe_patch(hub, json.loads((ref / "dependencies.json").read_text())["deviceHub"])
    run(sys.executable, hub / "BuildSupport/bootstrap_idevice.py", cwd=hub)
    rust_tools(work)
    rust = Path(tempfile.mkdtemp(dir=work, prefix="local-pair-")) / "guarded"
    pairing_guard.prepare(hub, rust)
    run("cargo", "build", "-j", "4", "--manifest-path", "Rust/Cargo.toml", "--package", "device-hub-ffi",
        "--release", "--locked", "--target", APPLE, cwd=rust)
    os.environ.update(WORK=str(work), EVIDENCE=str(out), HUB=str(hub), GUARDED=str(rust), APPLE_BASE=str(base), PROJECT=str(ROOT))
    if destination:
        os.environ.update(SKY_MODULES=str(out / "modules"), SKY_OBJECTS=str(out / "objects"),
                          SKY_HOST=str(out / "host"), SKY_CACHE=str(out / "cache"))
    run("bash", HERE / "check-ffi.sh", cwd=work)
    pins = json.loads((hub / "Packages/DeviceHubKit/Package.resolved").read_text())["pins"]
    needed = {"combine-schedulers", "swift-clocks", "swift-concurrency-extras", "swift-dependencies",
              "xctest-dynamic-overlay", "swift-syntax"}
    for pin in pins:
        if pin["identity"] in needed:
            checkout(work / pin["identity"], pin["location"], pin["state"]["revision"])
    checkout(work / "FluidAudio", "https://github.com/FluidInference/FluidAudio.git", FLUID)
    os.environ.pop("SDKROOT")
    for part in ("plugin", "deps", "core", "hub", "voice", "host"):
        run("bash", HERE / "check-modules.sh", part, cwd=work)
    if destination:
        sys.path.insert(0, str(ROOT / "xtool"))
        import skyphone
        skyphone.compile_wrappers(work, sdk, out / "objects")
        skyphone.make_kit(destination, out / "objects", out / "modules", work, sdk, hub, ROOT, rust)
        print("Validated iPhoneOS 27.3 input kit", destination)


if __name__ == "__main__":
    main()
