"""Download immutable WASI binaries. No npm package code or scripts run."""
import hashlib
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile

root = Path(__file__).resolve().parents[1]
cache = root / ".vendor"
cache.mkdir(exist_ok=True)
archive = cache / "runno-0.10.3.tgz"
if not archive.exists():
    subprocess.run(["curl", "-fsSL", "--retry", "3", "--max-time", "240",
                    "https://registry.npmjs.org/@runno/sandbox/-/sandbox-0.10.3.tgz",
                    "-o", archive], check=True)
if hashlib.sha256(archive.read_bytes()).hexdigest() != "dea5d72759983224d0ea976b442be8f3698c2257cee5d596def5239755aeac70":
    sys.exit("Runno SHA-256 mismatch")
target = root / "Engine" / "assets"
target.mkdir(exist_ok=True)
notices = cache / "engine-licenses"
notices.mkdir(exist_ok=True)
for notice in (root / "Engine" / "notices").glob("*.txt"):
    shutil.copyfile(notice, notices / notice.name)
with tarfile.open(archive) as package:
    for asset in ("python-3.11.3.wasm", "python-3.11.3.tar.gz", "wasmedge_quickjs.wasm",
                  "clang.wasm", "wasm-ld.wasm", "clang-fs.tar.gz"):
        with package.extractfile("package/dist/langs/" + asset) as src, (target / asset).open("wb") as dest:
            shutil.copyfileobj(src, dest)
    (notices / "runno.txt").write_bytes(package.extractfile("package/LICENSE").read())
