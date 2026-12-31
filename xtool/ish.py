"""Build the pinned upstream iSH interpreter and a portable Alpine fakefs seed."""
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

REV = "35bf43d137364ebbbc155be7d1d7aa980b49333d"
ISH = ("https://codeload.github.com/ish-app/ish/tar.gz/" + REV,
       "c1c034dee0ecd2656e2df6439963f1aa40cf2228b88105d88951246215937b93")
ALPINE = ("https://dl-cdn.alpinelinux.org/alpine/v3.22/releases/x86/alpine-minirootfs-3.22.8-x86.tar.gz",
          "8e30123124a53fde96125d4c45818f1c20adfcc32c7de7bfb0e3bc7c1b4d8f6e")
ROOT = Path(__file__).resolve().parents[1]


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


def compile_ish(src, dest, host):
    # Mirror upstream meson.build's kernel=ish, engine=asbestos targets. The VDSO
    # runs inside the guest. Offsets and gadgets use the host (iPhone) ABI.
    def run(*args, **kwargs):
        return subprocess.run(args, check=True, cwd=src,
                              env=dict(os.environ, SOURCE_DATE_EPOCH="1796543934"), **kwargs)

    arch = "x86_64" if host else "aarch64"
    platform = "linux" if host else "darwin"
    cc = ["clang", "-O2", "-std=gnu11", "-fvisibility=hidden", "-Wno-switch",
          "-DENGINE_ASBESTOS=1", "-DLOG_HANDLER_DPRINTF=1", "-I.",
          "-I" + str(ROOT / "Sources/DeviceShell/include"), f"-ffile-prefix-map={ROOT}=/Sauger",
          f"-ffile-prefix-map={src}=/iSH"]
    if host:
        cc += ["-fPIC"]
    else:
        cc += ["-target", "arm64-apple-ios17.0", "-isysroot", os.environ["SDKROOT"]]
    run("clang", "-target", "i386-linux", "-fuse-ld=lld", "-o", "vdso/libvdso.so.elf",
        "vdso/vdso.S", "vdso/vdso.c", "-nostdlib", "-Wl,-T,vdso/vdso.lds",
        "-Wl,--hash-style,sysv", "-shared", "-fPIC")
    asm = run(*cc, "-include", "tools/staticdefine.h", "-S", "asbestos/offsets.c",
              "-o", "-", stdout=subprocess.PIPE, text=True).stdout
    offsets = re.findall(r'\.ascii\s+"->(\w+)\s+[$#]?(\S+) ', asm)
    assert len(offsets) > 10
    (src / "cpu-offsets.h").write_text("".join(f"#define {k} {v}\n" for k, v in offsets))
    meson = (src / "meson.build").read_text().split("elif get_option('kernel')")[0]
    sources = re.findall(r"'((?:emu|asbestos|fs|kernel|util)/[\w/-]+\.c)'", meson)
    sources.remove("asbestos/offsets.c")
    sources += [f"asbestos/gadgets-{arch}/{name}.S" for name in
                ("entry", "memory", "control", "math", "bits", "string", "misc")]
    sources += [f"platform/{platform}.c"]
    sources += sorted((ROOT / "xtool/linux").glob("*.c"))

    def compile_one(source):
        obj = Path(source).stem + "-" + str(sources.index(source)) + ".o"
        run(*cc, "-c", source, "-o", obj)
        return obj

    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        objects = list(pool.map(compile_one, sources))
    run("llvm-ar", "rcs", "ish.a", *objects)
    shutil.copyfile(src / "ish.a", dest / "ish.a")


def seed(alpine, dest):
    # Upstream fakefs stores Linux symlinks as ordinary files with a Linux
    # S_IFLNK entry in meta.db. Never materialise archive links on the host.
    with tarfile.open(alpine) as tar, sqlite3.connect(":memory:") as db:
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
            if name.startswith("/") or ".." in name.split("/") or not (entry.isdir() or entry.isfile() or entry.issym()):
                raise ValueError("Unsupported rootfs entry " + name)
            data = (entry.linkname.encode() if entry.issym() else
                    tar.extractfile(entry).read() if entry.isfile() else None)
            if name == "lib/apk/db/installed":
                (dest / "alpine-packages.txt").write_bytes(data)
            kind = stat.S_IFDIR if entry.isdir() else stat.S_IFLNK if entry.issym() else stat.S_IFREG
            records[name] = (kind | entry.mode, entry.uid, entry.gid, data)
        records["workspace"] = (stat.S_IFDIR | 0o755, 0, 0, None)
        # npm's env-node shebang should use the same interpreter flags as
        # interactive node. V8 rejects --single-threaded in NODE_OPTIONS.
        records["usr/local/bin/node"] = (stat.S_IFREG | 0o755, 0, 0, b"""#!/bin/sh
if [ ! -x /usr/bin/node ]; then
    echo 'Install Alpine Node first: apk add nodejs npm' >&2
    exit 127
fi
exec /usr/bin/node --jitless --single-threaded "$@"
""")
        with gzip.GzipFile(filename=dest / "Alpine.gz", mode="wb", mtime=0) as out:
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


def build(dest, cache, host=False):
    dest.mkdir(exist_ok=True, parents=True)
    cache.mkdir(exist_ok=True, parents=True)
    seed(fetch(cache, ALPINE), dest)
    with tempfile.TemporaryDirectory() as scratch:
        with tarfile.open(fetch(cache, ISH)) as archive:
            archive.extractall(scratch, filter="data")
        src = Path(scratch) / ("ish-" + REV)
        for patch in sorted((ROOT / "xtool/linux").glob("*.patch")):
            subprocess.run(["patch", "-p1", "-i", patch], check=True, cwd=src)
        compile_ish(src, dest, host)
        for name in ("LICENSE.md", "LICENSE.IOS"):
            shutil.copyfile(src / name, dest / ("ish-" + name))
        shutil.copyfile("/usr/share/common-licenses/GPL-3", dest / "GPL-3.txt")
        shutil.copyfile("/usr/share/common-licenses/GPL-2", dest / "GPL-2.txt")
        digest = hashlib.sha256((dest / "Alpine.gz").read_bytes()).hexdigest()
        (dest / "Alpine.sha256").write_text(digest + "\n")
        (dest / "sources.txt").write_text(
            "iSH " + REV + ", GPLv3 with LICENSE.IOS. Sauger changes in xtool/linux/ and xtool/ish.py.\n"
            + "\n".join(url + " SHA256 " + sha for url, sha in (ISH, ALPINE)) +
            "\nAlpine package origins, versions, licenses and aports commits: alpine-packages.txt.\n"
            "Recipes: https://gitlab.alpinelinux.org/alpine/aports\n"
            "Sources: https://distfiles.alpinelinux.org/distfiles/v3.22/\n"
            "Alpine Linux is a separate guest distribution. /usr/local/bin/node is a Sauger shell wrapper.\n"
            "The initial filesystem adds /workspace and fakefs metadata. Installed packages are not bundled.\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("dest", type=Path)
    parser.add_argument("--cache", type=Path, required=True)
    parser.add_argument("--host", action="store_true", help="Build x86_64 Linux test harness library")
    args = parser.parse_args()
    build(args.dest.resolve(), args.cache.resolve(), args.host)
