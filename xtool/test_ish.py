"""Smoke-test a built iSH host archive without packaging an IPA."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile

from ish import ROOT


def run(host, packages, rounds=1):
    host = host.resolve()
    seed = host / "Alpine.gz"
    assert hashlib.sha256(seed.read_bytes()).hexdigest() == (host / "Alpine.sha256").read_text().strip()
    with tempfile.TemporaryDirectory(dir=host) as tmp:
        base = Path(tmp)
        workspace = base / "project"
        workspace.mkdir()
        guest = base / "test"
        subprocess.run(["clang", "-DSAUGER_ISH", "-I" + str(ROOT / "Sources/DeviceShell/include"),
                        ROOT / "Sources/DeviceShell/LinuxSeed.c", ROOT / "xtool/linux/tests/guest.c",
                        host / "ish.a", "-lm", "-lz", "-l:libsqlite3.so.0", "-lpthread", "-o", guest], check=True)

        def execute(cmd, *lines, restricted=False, timeout=30, required=True, expected=None):
            env = dict(os.environ)
            if restricted:
                env["TEST_RESTRICTED"] = "1"
            root = base / ("isolated" if restricted else "root")
            print("$", cmd, flush=True)
            try:
                result = subprocess.run([guest, seed, root, workspace, cmd, *lines], timeout=timeout, env=env,
                                        stdout=subprocess.PIPE if expected else None, text=True)
            except subprocess.TimeoutExpired:
                if required:
                    raise
                print("Timed out.", flush=True)
                return False
            if expected:
                print(result.stdout, end="")
            print("exit_code=" + str(result.returncode), flush=True)
            if required:
                result.check_returncode()
            if expected and expected not in result.stdout.splitlines():
                print("Missing expected output:", expected, flush=True)
                return False
            return result.returncode == 0

        execute("uname -msr; tty; cat /etc/alpine-release; read x; echo \"$x\" > from-guest; echo state > /root/marker",
                "hello\n")
        assert (workspace / "from-guest").read_text() == "hello\n"
        (workspace / "from-host").write_text("changed\n")
        execute('test "$(cat from-host)" = changed && test "$(cat /root/marker)" = state')
        # An occupied address hint must not replace an earlier mapping.
        # Exercise the guest ABI directly, before downloading any packages.
        subprocess.run(["clang", "-target", "i386-linux", "-fuse-ld=lld", "-ffreestanding",
                        "-nostdlib", "-static", "-O2", ROOT / "xtool/linux/tests/mmap-hint.c",
                        "-o", workspace / "mmap-hint"], check=True)
        execute("./mmap-hint")
        # This native test deliberately goes past the Swift command allowlist to
        # check that the guest kernel itself refuses socket creation.
        execute("test ! -e /root/marker && ! busybox nc -l -s 127.0.0.1 -p 0", restricted=True, timeout=5)
        if not packages:
            return
        execute("apk add --no-progress bash git python3 nodejs npm", timeout=600)
        execute("bash -c 'a=(a b); echo \"$BASH_VERSION ${a[1]}\"'")
        execute("git --version; cd /root; git init repo && cd repo && echo ok > file && git add file && git status --short")
        execute("python3 -c 'import sys; print(sys.version, sum(range(100)))'")
        results = []
        for iteration in range(rounds):
            # Each call starts a separate host process and boots the guest.
            # Keep installed packages but give each round a clean project.
            if iteration:
                workspace = base / f"project-{iteration}"
                workspace.mkdir()
            print(f"Node/npm round {iteration + 1}/{rounds}", flush=True)
            results.append(execute("node --version && node -e 'console.log(6*7)'", required=False, expected="42"))
            (workspace / "package.json").write_text("""{"scripts":{"test":"node -e 'console.log(6*7)'"}}""")
            results.append(execute("npm --version", timeout=120, required=False))
            results.append(execute("npm test", timeout=120, required=False, expected="42"))
            results.append(execute("npm install --offline --no-audit --ignore-scripts --no-fund",
                                   timeout=120, required=False))
            lock = workspace / "package-lock.json"
            if not lock.is_file() or not json.loads(lock.read_text()).get("lockfileVersion"):
                print("npm install did not produce a valid package-lock.json", flush=True)
                results.append(False)
        if not all(results):
            raise SystemExit("Node/npm compatibility check failed. Inspect the individual exit codes. "
                             "For 132/139 verify mmap.patch was applied and rebuild the host archive.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("host", type=Path)
    parser.add_argument("--packages", action="store_true", help="Install and exercise current Alpine packages in a fresh guest")
    parser.add_argument("--rounds", type=int, default=1, help="Repeat all four Node/npm checks in clean projects")
    args = parser.parse_args()
    if args.rounds < 1 or (args.rounds != 1 and not args.packages):
        parser.error("--rounds requires --packages and a positive integer")
    run(args.host, args.packages, args.rounds)
