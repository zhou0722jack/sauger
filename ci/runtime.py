"""Assemble the ARM64 command runtime from a pinned subset of RootHide packages."""
import hashlib
import io
import json
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
from concurrent.futures import ThreadPoolExecutor

INDEX = Path(__file__).with_name("roothide.lock.json")
ORIGIN = "https://roothide.github.io/procursus/"
COMMANDS = {"bash", "git", "cat", "ls", "head", "tail", "wc", "sort", "uniq", "mkdir",
            "touch", "cp", "mv", "rm", "chmod", "env", "cut", "tr", "grep", "sed", "sleep"}
ROOT = "@loader_path/.jbroot/usr/lib"
PCRE_URL = "https://github.com/PCRE2Project/pcre2/releases/download/pcre2-10.50/pcre2-10.50.tar.gz"
PCRE_SHA = "6b82c13aec938cc8187e31d067277160ebd2262524c3ecd2dbf392511d623e4d"


def fetch(file, url, digest):
    if not file.exists():
        subprocess.run(["curl", "--fail", "--silent", "--show-error", "--location",
                        "--retry", "3", "--max-time", "90", "-o", file, url], check=True)
    if hashlib.sha256(file.read_bytes()).hexdigest() != digest:
        raise ValueError(f"SHA-256 mismatch for {file.name}")
    return file


def package(item, cache):
    name, (path, digest) = item
    file = fetch(cache / (name + ".deb"), ORIGIN + path.replace("+", "%2B"), digest)
    data = subprocess.check_output(["tar", "-xOf", file, "data.tar.zst"])
    if shutil.which("zstd"):
        raw = subprocess.check_output(["zstd", "-dq", "-c"], input=data)
    else:
        import zstandard
        raw = zstandard.ZstdDecompressor().stream_reader(data).read()
    # Do not run maintainer scripts or extract the package's filesystem links.
    result = {}
    with tarfile.open(fileobj=io.BytesIO(raw)) as tar:
        for entry in tar:
            path = entry.name.removeprefix("./")
            base = Path(path).name
            if entry.isfile() and (
                (path.startswith("usr/bin/") and base in COMMANDS)
                or (path.startswith("usr/lib/") and base.endswith(".dylib"))
                or path in ("usr/libexec/git-core/git-remote-http", "etc/ssl/certs/cacert.pem",
                            "usr/share/terminfo/x/xterm-256color")
                or path.startswith(("usr/share/git-core/templates/", "usr/share/doc/"))
            ):
                result[path] = tar.extractfile(entry).read()
            elif entry.issym() and path.startswith("usr/lib/") and base.endswith(".dylib"):
                result[path] = Path(entry.linkname).name
    return result


def arm64(data):
    if data[:4] == b"\xca\xfe\xba\xbe":
        for i in range(struct.unpack_from(">I", data, 4)[0]):
            cpu, subtype, offset, size, _ = struct.unpack_from(">5I", data, 8 + i * 20)
            if cpu == 0x100000c and subtype == 0:
                data = data[offset:offset+size]
                break
    if struct.unpack_from("<III", data) != (0xfeedfacf, 0x100000c, 0):
        raise ValueError("Expected arm64 Mach-O")
    return data


def commands(data):
    offset = 32
    for _ in range(struct.unpack_from("<I", data, 16)[0]):
        kind, size = struct.unpack_from("<II", data, offset)
        if kind in (12, 0x80000018, 0x8000001c, 0x8000001f, 0x20):
            pos = struct.unpack_from("<I", data, offset+8)[0]
            yield kind, data[offset+pos:offset+size].split(b"\0")[0].decode()
        offset += size


def dependencies(data):
    for kind, path in commands(data):
        if kind != 0x8000001c and not path.startswith(("/usr/lib/", "/System/Library/")):
            if not path.startswith(("@rpath/", ROOT + "/")):
                raise ValueError(f"Unknown dependency {path}")
            yield Path(path).name


def build_regex(cache, out):
    # Git probes PCRE2_CONFIG_JIT. Build the ABI-compatible 8-bit library without JIT.
    archive = fetch(cache / "pcre.tar.gz", PCRE_URL, PCRE_SHA)
    subprocess.run(["tar", "-xzf", archive, "-C", cache], check=True)
    src = cache / "pcre2-10.50"
    build = cache / "regex"
    subprocess.run(["cmake", "-S", src, "-B", build, "-G", "Xcode",
                    "-DCMAKE_SYSTEM_NAME=iOS", "-DCMAKE_OSX_SYSROOT=iphoneos",
                    "-DCMAKE_OSX_ARCHITECTURES=arm64", "-DCMAKE_OSX_DEPLOYMENT_TARGET=17.0",
                    "-DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO", "-DBUILD_SHARED_LIBS=ON",
                    "-DPCRE2_SUPPORT_JIT=OFF", "-DPCRE2_BUILD_TESTS=OFF",
                    "-DPCRE2_BUILD_PCRE2GREP=OFF", "-DPCRE2_SUPPORT_UNICODE=ON"], check=True)
    subprocess.run(["cmake", "--build", build, "--config", "Release", "--target", "pcre2-8-shared",
                    "--", "-quiet", "CODE_SIGNING_ALLOWED=NO"], check=True)
    lib = next(build.rglob("libpcre2-8.dylib"))
    shutil.copyfile(src / "LICENCE.md", out / "notices" / "PCRE2.md")
    return lib.read_bytes()


def assemble(cache, out, regex):
    lock = json.loads(INDEX.read_text())
    files = {}
    with ThreadPoolExecutor(5) as pool:
        for group in pool.map(lambda item: package(item, cache), lock.items()):
            files.update(group)
    libs = {Path(k).name: v for k, v in files.items() if k.endswith(".dylib")}
    libs["libpcre2-8.0.dylib"] = regex
    selected = {"bin/" + n: files["usr/bin/" + n] for n in sorted(COMMANDS)}
    for name in ("git-remote-http", "git-remote-https"):
        selected["bin/" + name] = files["usr/libexec/git-core/git-remote-http"]
    todo = list(selected)
    while todo:
        name = todo.pop()
        data = selected[name] = arm64(selected[name])
        for dep in dependencies(data):
            target = "lib/" + dep
            if target in selected:
                continue
            value = libs[dep]
            if isinstance(value, str):
                value = libs[value]
            selected[target] = value
            todo.append(target)
    for name, data in selected.items():
        file = out / name
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_bytes(data)
        file.chmod(0o755)
    for name, data in files.items():
        target = None
        if name.startswith("usr/share/doc/") and Path(name).name.lower().startswith(("copying","license","copyright")):
            target = out / "notices" / Path(name).parent.name / Path(name).name
        elif name.startswith("usr/share/git-core/templates/") and not name.endswith(".sample"):
            target = out / "templates" / Path(name).relative_to("usr/share/git-core/templates")
        elif name.endswith("/xterm-256color"):
            target = out / "terminfo/x/xterm-256color"
        elif name.endswith("/cacert.pem"):
            target = out / "cacert.pem"
        if target:
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(data)
    shutil.copyfile(INDEX, out / "notices" / INDEX.name)
    print(f"Selected {len(selected)} Mach-O files from {len(lock)} pinned packages and PCRE2")
    return selected


def relocate(out, selected):
    for name, data in selected.items():
        file = out / name
        local = "@loader_path/../lib" if name.startswith("bin/") else "@loader_path"
        args = []
        for kind, path in commands(data):
            if kind == 0x8000001c and path == ROOT:
                args += ["-rpath", ROOT, local]
            elif kind != 0x8000001c and path.startswith(ROOT + "/"):
                args += ["-change", path, "@rpath/" + Path(path).name]
        if args:
            subprocess.run(["xcrun", "install_name_tool", *args, file], check=True)
        patched = arm64(file.read_bytes())
        paths = list(commands(patched))
        for dep in dependencies(patched):
            if (0x8000001c, local) not in paths or not (out / "lib" / dep).is_file():
                raise ValueError(f"{name} cannot resolve {dep}")
        if any(p.startswith(ROOT + "/") for _,p in paths):
            raise ValueError(f"{name} still has an external load path")


if __name__ == "__main__":
    output = Path(sys.argv[1]).resolve()
    (output / "notices").mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as directory:
        cache = Path(directory)
        selected = assemble(cache, output, build_regex(cache, output))
        relocate(output, selected)
