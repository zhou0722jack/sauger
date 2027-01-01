"""LinuxRunner's ARM64 threaded interpreter. No app, JIT, graphics or host handlers."""
import argparse
import concurrent.futures
import gzip
import hashlib
import os
from pathlib import Path
import re
import shutil
import sqlite3
import stat
import struct
import subprocess
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]

REV = "f97a5264a55344002222c26d5fa8732aac3c6f6c"
RUNNER = ("https://codeload.github.com/mxhm11cr/LinuxRunner/tar.gz/" + REV,
          "be064792a774f79872934969272c24f4653756126a0685db8acf07b5cda717ff")
# arm64v8/debian:trixie-slim, OCI layer digest from trixie/slim/oci/index.json.
DEBIAN = ("https://raw.githubusercontent.com/debuerreotype/docker-debian-artifacts/"
          "c6456e3451089a15330de6fa33c75d47fa1ef247/trixie/slim/oci/blobs/rootfs.tar.gz",
          "9ecb652be573c707bd41b8b97f2597c2edd52a5ca421b966f5c8fc8a118ba6ed")
LINUX = ROOT / "xtool/linux"


def fetch(cache, item):
    url, digest = item
    path = cache / digest
    if not path.exists():
        with tempfile.NamedTemporaryFile(dir=cache) as tmp:
            subprocess.run(["curl", "--proto", "=https", "-fsSL", "--retry", "3",
                            url, "-o", tmp.name], check=True)
            if hashlib.sha256(Path(tmp.name).read_bytes()).hexdigest() != digest:
                raise ValueError("Unexpected SHA256 for " + url)
            shutil.copyfile(tmp.name, path)
    if hashlib.sha256(path.read_bytes()).hexdigest() != digest:
        raise ValueError("Corrupt cache entry " + str(path))
    return path


def seed(archive, dest):
    # Upstream fakefs stores Linux symlinks as ordinary files with a Linux
    # S_IFLNK entry in meta.db. Never materialise archive links on the host.
    with tarfile.open(archive) as tar, sqlite3.connect(":memory:") as db:
        db.executescript("""
          CREATE TABLE meta (db_inode integer);
          INSERT INTO meta VALUES (0);
          CREATE TABLE stats (inode integer primary key, stat blob);
          CREATE TABLE paths (path blob primary key, inode integer);
        """)
        records = {}
        for entry in tar:
            name = entry.name.removeprefix("./")
            if name == ".":
                name = ""
            if name.startswith("/") or ".." in name.split("/") or name in records:
                raise ValueError("Unsupported rootfs entry " + name)
            # The OCI layer contains build-time InRelease caches. Our seed
            # format recreates files with installation-time mtimes, so APT
            # would request If-Modified-Since: today and reuse expired metadata
            # after a 304. Let APT fetch all three signed releases on first use.
            if entry.isfile() and re.fullmatch(r"var/lib/apt/lists/[^/]+_InRelease", name):
                continue
            if entry.islnk():
                # Expand Debian's perl hard link into two ordinary payloads.
                original = records[entry.linkname]
                if not stat.S_ISREG(original[0]):
                    raise ValueError("Invalid hard link " + name)
                records[name] = original
                continue
            if not (entry.isdir() or entry.isfile() or entry.issym()):
                raise ValueError("Unsupported rootfs entry " + name)
            data = (entry.linkname.encode() if entry.issym() else
                    tar.extractfile(entry).read() if entry.isfile() else None)
            if name == "var/lib/dpkg/status":
                (dest / "debian-packages.txt").write_bytes(data)
            kind = stat.S_IFDIR if entry.isdir() else stat.S_IFLNK if entry.issym() else stat.S_IFREG
            records[name] = (kind | entry.mode, entry.uid, entry.gid, data)
        records["workspace"] = (stat.S_IFDIR | 0o755, 0, 0, None)
        shell = records["usr/bin/dash"][3]
        if shell[:6] != b"\x7fELF\x02\x01" or shell[18:20] != b"\xb7\x00":
            raise ValueError("Expected AArch64 /bin/dash")
        records["dev/pts"] = (stat.S_IFDIR | 0o755, 0, 0, None)
        records["dev/shm"] = (stat.S_IFDIR | 0o1777, 0, 0, None)
        for name in ("fd", "stdin", "stdout", "stderr"):
            suffix = {"fd": "", "stdin": "/0", "stdout": "/1", "stderr": "/2"}[name]
            records["dev/" + name] = (stat.S_IFLNK | 0o777, 0, 0, ("/proc/self/fd" + suffix).encode())
        with gzip.GzipFile(filename=dest / "Debian.gz", mode="wb", mtime=0) as out:
            def emit(path, payload):
                out.write(struct.pack("<II", len(path), 0xffffffff if payload is None else len(payload)))
                out.write(path)
                if payload:
                    out.write(payload)

            for index, (name, (mode, uid, gid, data)) in enumerate(sorted(records.items()), 1):
                path = ("/" + name if name else "").encode()
                db.execute("insert into stats values (?,?)", (index, struct.pack("<IIII", mode, uid, gid, 0)))
                db.execute("insert into paths values (?,?)", (path, index))
                emit(b"data" + path, data)
            db.commit()
            emit(b"meta.db", db.serialize())
            emit(b"", b"")


def compile_runner(src, dest, sysroot):
    def run(*args, **kwargs):
        return subprocess.run(args, check=True, cwd=src,
                              env=dict(os.environ, SOURCE_DATE_EPOCH="1796543934"), **kwargs)

    cc = ["clang", "-O2", "-std=gnu11", "-fvisibility=hidden", "-Wno-switch",
          "-DGUEST_ARM64=1", "-DENGINE_ASBESTOS=1", "-DLOG_HANDLER_DPRINTF=1", "-I.",
          "-I" + str(ROOT / "Sources/DeviceShell/include"), f"-ffile-prefix-map={ROOT}=/Sauger",
          f"-ffile-prefix-map={src}=/LinuxRunner"]
    if sysroot:
        cc += ["-target", "aarch64-linux-gnu", "--sysroot=" + str(sysroot),
               "-isystem", str(sysroot / "usr/aarch64-linux-gnu/include"), "-fPIC"]
    else:
        cc += ["-target", "arm64-apple-ios17.0", "-isysroot", os.environ["SDKROOT"],
               "-D_XOPEN_SOURCE=700", "-D_DARWIN_C_SOURCE"]
    run("clang", "-target", "aarch64-linux-gnu", "-fuse-ld=lld", "-o", "vdso.elf",
        "vdso/arm64/vdso.S", "vdso/arm64/vdso.c", "-nostdlib", "-Wl,-T,vdso/arm64/vdso.lds",
        "-Wl,--hash-style,sysv", "-shared", "-fPIC", "-ffreestanding")
    run("python3", "vdso/arm64/embed.py", "vdso.elf", "vdso_blob.c", "2")
    asm = run(*cc, "-include", "tools/staticdefine.h", "-S", "asbestos/offsets.c",
              "-o", "-", stdout=subprocess.PIPE, text=True).stdout
    offsets = re.findall(r'\.ascii\s+"->(\w+)\s+[$#]?(\S+) ', asm)
    assert len(offsets) > 30
    (src / "cpu-offsets.h").write_text("".join(f"#define {k} {v}\n" for k, v in offsets))
    meson = (src / "meson.build").read_text()
    omit = {"asbestos/offsets.c", "asbestos/guest-arm64/jit.c", "fs/sys.c", "fs/drm.c",
            "fs/dmabuf.c", "fs/gpu.c", "fs/proc/ish.c", "fs/proc/net.c", "kernel/native_fs.c",
            "kernel/native_io.c", "fs/fake-rebuild.c"}
    sources = [p for p in re.findall(r"'((?:platform|emu|asbestos|fs|kernel|util)/[\w/-]+\.c)'", meson)
               if p not in omit]
    sources += [f"asbestos/guest-arm64/gadgets-aarch64/{name}.S"
                for name in ("entry", "memory", "control", "math", "bits", "crypto")]
    sources += ["vdso_blob.c", "platform/linux.c" if sysroot else "platform/darwin.c",
                LINUX / "bridge.c", LINUX / "workspace.c"]

    def compile_one(source):
        obj = Path(source).stem + "-" + str(sources.index(source)) + ".o"
        run(*cc, "-c", source, "-o", obj)
        return obj

    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        objects = list(pool.map(compile_one, sources))
    run("llvm-ar", "rcs", "runner.a", *objects)
    shutil.copyfile(src / "runner.a", dest / "runner.a")


def build(dest, cache, sysroot=None):
    dest.mkdir(exist_ok=True, parents=True)
    cache.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory() as scratch:
        with tarfile.open(fetch(cache, RUNNER)) as archive:
            archive.extractall(scratch, filter="data")
        src = Path(scratch) / ("LinuxRunner-" + REV)
        for name in ("arm64.patch", "migration.patch", "runner-init.patch"):
            subprocess.run(["patch", "--fuzz=0", "-p1", "-i", LINUX / name], check=True, cwd=src)
        compile_runner(src, dest, sysroot)
        for name in ("LICENSE.md", "LICENSE.IOS", "SOURCE_ORIGIN.txt", "THIRD_PARTY_NOTICES.md"):
            shutil.copyfile(src / name, dest / ("runner-" + name))
    for version in (2, 3):
        license_name = f"GPL-{version}"
        shutil.copyfile(Path("/usr/share/common-licenses") / license_name, dest / (license_name + ".txt"))
    seed(fetch(cache, DEBIAN), dest)
    digest = hashlib.sha256((dest / "Debian.gz").read_bytes()).hexdigest()
    (dest / "Debian.sha256").write_text(digest + "\n")
    (dest / "runner-sources.txt").write_text(
        "LinuxRunner " + REV + ", GPLv3 + LICENSE.IOS. Modified by Sauger 2027-01-01.\n"
        "Only the CLI interpreter and kernel subset are used. The original app, JIT, graphics and "
        "external app dependencies listed in upstream notices are not bundled. GPL texts: GPL-3.txt and GPL-2.txt.\n"
        "See xtool/arm64.py and xtool/linux/ for build glue and changes.\n"
        + "\n".join(url + " SHA256 " + sha for url, sha in (RUNNER, DEBIAN)) +
        "\nDebian trixie arm64 guest, packages and source versions in debian-packages.txt.\n"
        "Licenses: /usr/share/doc/*/copyright and /usr/share/common-licenses in the guest.\n"
        "Sources: https://snapshot.debian.org/package/ (see Source or Package and Version).\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("dest", type=Path)
    parser.add_argument("--cache", type=Path, required=True)
    parser.add_argument("--linux-sysroot", type=Path, help="Build AArch64 Linux test archive")
    args = parser.parse_args()
    build(args.dest.resolve(), args.cache.resolve(), args.linux_sysroot and args.linux_sysroot.resolve())
