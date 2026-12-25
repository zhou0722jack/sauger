"""Prepare immutable browser/compiler modules. Never install or run package scripts."""
import hashlib
import io
from pathlib import Path
import subprocess
import tarfile

root = Path(__file__).resolve().parents[1]
cache = root / ".vendor/frontend"
assets = root / "Engine/assets/frontend"
notices = root / ".vendor/engine-licenses"
for folder in (cache, assets, notices):
    folder.mkdir(parents=True, exist_ok=True)

def extract(package, version, digest, modules):
    name = package.split("/")[-1]
    archive = cache / f"{name}-{version}.tgz"
    if not archive.exists():
        subprocess.run(["curl","-fsSL","--retry","3","--max-time","120",
                        f"https://registry.npmjs.org/{package}/-/{archive.name}", "-o", str(archive)], check=True)
    data = archive.read_bytes()
    if hashlib.sha256(data).hexdigest() != digest:
        raise ValueError(f"Invalid npm archive: {archive.name}")
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tar:
        (notices / f"{name}.txt").write_bytes(tar.extractfile("package/LICENSE").read())
        for source, target in modules.items():
            raw = tar.extractfile("package/"+source).read()
            if target == "compiler.js":
                # Expose a private function to JavaScriptCore. The SFC is supplied as
                # a string argument, never concatenated into the evaluated program.
                body, marker, exports = raw.rpartition(b"\nexport { ")
                if not marker or b"parse$2 as parse" not in exports:
                    raise ValueError("Unexpected Vue compiler")
                raw = b"(function(){\n" + body + b"\n" + (root / "ci/frontend-sfc.js").read_bytes() + b"\n})()"
            (assets / target).write_bytes(raw)

extract("vue","3.5.13","d28cf28245139a84ab37fa3aee023be0857d235ad5887af5d856ccbe57a0e1df",
        {"dist/vue.runtime.esm-browser.prod.js":"vue.js"})
extract("@vue/compiler-sfc","3.5.13","dcb60c8aee871af3715e208a2a0f45c876821c100d528359fb27d1f3a00c4e9f",
        {"dist/compiler-sfc.esm-browser.js":"compiler.js"})
extract("react","18.3.1","8d9bed01a672e7eaf387942d781ad47c6a43089a30a0306060f9fd5ac7870347",
        {"umd/react.production.min.js":"react.js","cjs/react-jsx-runtime.production.min.js":"jsx.js"})
extract("react-dom","18.3.1","031d4427a99f2f3f6cac18bbbf308594a67e4f47d10f4896fdec446505b040e0",
        {"umd/react-dom.production.min.js":"dom.js"})
