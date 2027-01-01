"""Run LinuxRunner itself on AArch64 Linux or under qemu-aarch64 on x86_64."""
import argparse
import hashlib
from pathlib import Path
import shutil
import sqlite3
import struct
import subprocess
import tempfile
import time

from arm64 import LINUX, ROOT


def damaged_roots(base):
    with sqlite3.connect(":memory:") as db:
        db.executescript("""
            CREATE TABLE meta (db_inode integer);
            INSERT INTO meta VALUES (0);
            CREATE TABLE stats (inode integer primary key, stat blob);
            CREATE TABLE paths (path blob primary key, inode integer);
            INSERT INTO paths VALUES (x'', 1);
        """)
        db.execute("INSERT INTO stats VALUES (1, ?)", (struct.pack("<IIII", 0o40755, 0, 0, 0),))
        db.commit()
        cases = {"garbage": b"not a database", "empty": b"", "truncated": db.serialize()[:128]}
        for name, mutation in [
            ("schema", "ALTER TABLE stats RENAME COLUMN stat TO bad"),
            ("migration", "CREATE INDEX inode_to_path ON paths (inode, path)"),
            ("blob", "UPDATE stats SET stat=x'01'"),
            ("future", "PRAGMA user_version=99"),
        ]:
            db.execute("SAVEPOINT bad")
            db.execute(mutation)
            cases[name] = db.serialize()
            db.execute("ROLLBACK TO bad")
            db.execute("RELEASE bad")
    for name, data in cases.items():
        (base / name / "data").mkdir(parents=True)
        (base / name / "data/sentinel").write_bytes(b"keep")
        (base / name / "meta.db").write_bytes(data)
    return cases


def check_apt_seed(data):
    # Never give old InRelease files a new mtime. An empty lists directory is
    # valid, but all upstream repositories and their keyring must still exist.
    lists = data / "var/lib/apt/lists"
    assert lists.is_dir() and not list(lists.glob("*_InRelease")), "stale APT release cache"
    sources = (data / "etc/apt/sources.list.d/debian.sources").read_text()
    assert "URIs: http://deb.debian.org/debian\nSuites: trixie trixie-updates\n" in sources
    assert "URIs: http://deb.debian.org/debian-security\nSuites: trixie-security\n" in sources
    keyring = "usr/share/keyrings/debian-archive-keyring.pgp"
    assert sources.count("Signed-By: /" + keyring) == 2 and (data / keyring).stat().st_size > 0


def run(host, sysroot, qemu, packages):
    seed = host / "Debian.gz"
    assert hashlib.sha256(seed.read_bytes()).hexdigest() == (host / "Debian.sha256").read_text().strip()
    with tempfile.TemporaryDirectory(dir=host) as tmp:
        base = Path(tmp)
        cc = ["clang", "-O2", "-target", "aarch64-linux-gnu", "--sysroot=" + str(sysroot),
              "--gcc-toolchain=" + str(sysroot / "usr"), "-isystem", sysroot / "usr/aarch64-linux-gnu/include",
              "-fuse-ld=lld", "-static"]
        tests = LINUX / "tests"
        subprocess.run([*cc, tests / "arm64-probe.c", "-o", base / "probe"], check=True)
        header = (base / "probe").read_bytes()[:20]
        assert header[:6] == b"\x7fELF\x02\x01" and header[18:] == b"\xb7\x00"
        shutil.copy(base / "probe", host / "arm64-probe")
        for name in ("work1", "work2"):
            work = base / name
            work.mkdir()
            shutil.copy(base / "probe", work / "probe")
        work = base / "work1"
        (work / "owned").write_text("host")
        (work / ".git").mkdir()
        (work / ".env").write_text("hidden")
        (work / "link").symlink_to("../work2")
        (base / "private").write_text("private")
        (work / "hard").hardlink_to(base / "private")

        def build(source, output):
            subprocess.run([*cc, "-DSAUGER_ARM64", "-DGUEST_ARM64", "-I" + str(ROOT / "Sources/DeviceShell/include"),
                            ROOT / "Sources/DeviceShell/LinuxSeed.c", tests / source, host / "runner.a",
                            "-L" + str(sysroot / "usr/lib/aarch64-linux-gnu"), "-lsqlite3", "-lz", "-lm",
                            "-lpthread", "-o", base / output], check=True)

        prefix = [qemu] if qemu else []
        build("arm64-sessions.c", "sessions")
        cases = damaged_roots(base)
        subprocess.run([*prefix, "./sessions", seed], cwd=base, check=True, timeout=240)
        for name, data in cases.items():
            assert (base / name / "meta.db").read_bytes() == data, name
            assert (base / name / "data/sentinel").read_bytes() == b"keep", name
        assert not (base / "work2/replayed").exists()
        assert (work / "written").read_text() == "guest\n"
        assert not (base / "work2/denied").exists() and not (base / "work2/blocked").exists()
        assert not (base / "root1/data/bin").is_symlink()
        check_apt_seed(base / "root1/data")
        build("guest.c", "guest")

        def execute(command):
            subprocess.run([*prefix, "./guest", seed, base / "root1", work, command],
                           cwd=base, check=True, timeout=2400 if packages else 60)

        before = int(time.time())
        execute("date -u +%s > /workspace/guest-time")
        assert before <= int((work / "guest-time").read_text()) <= int(time.time())
        execute("test $(cat /root/state) = private && dpkg --print-architecture && apt-get --version")
        if packages:
            execute("getent ahostsv4 deb.debian.org")
            execute("apt-get -o APT::Update::Error-Mode=any update")
            lists = base / "root1/data/var/lib/apt/lists"
            for suite in ("trixie", "trixie-updates", "trixie-security"):
                assert list(lists.glob(f"*_dists_{suite}_InRelease")), suite
            execute("DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "
                    "hello python3 ca-certificates")
            # Each execution starts a fresh interpreter on the same persisted root.
            execute("dpkg-query -W hello python3 ca-certificates && hello && python3 --version")
            execute("python3 -c 'import platform; print(platform.machine(), sum(range(101))); "
                    "assert platform.machine() == \"aarch64\" and sum(range(101)) == 5050'")
            # Exercise the guest's system CA bundle and hostname verification.
            # A repository can publish a newer signed release during the test,
            # so log response hashes without comparing across different times.
            (work / "releases.py").write_text("""import hashlib, ssl, urllib.request
context = ssl.create_default_context()
assert context.check_hostname and context.verify_mode == ssl.CERT_REQUIRED
for path in ("debian/dists/trixie", "debian/dists/trixie-updates", "debian-security/dists/trixie-security"):
    for scheme in ("http", "https"):
        url = scheme + "://deb.debian.org/" + path + "/InRelease"
        with urllib.request.urlopen(url, timeout=60, context=context) as response:
            data = response.read()
            assert response.status == 200 and data.startswith(b"-----BEGIN PGP SIGNED MESSAGE-----")
            print(url, response.status, hashlib.sha256(data).hexdigest())
""")
            execute("python3 /workspace/releases.py")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("host", type=Path)
    parser.add_argument("--linux-sysroot", type=Path, required=True)
    parser.add_argument("--qemu", type=Path)
    parser.add_argument("--packages", action="store_true")
    args = parser.parse_args()
    run(args.host.resolve(), args.linux_sysroot.resolve(), args.qemu and args.qemu.resolve(), args.packages)
