#!/usr/bin/env bash
set -euo pipefail

SRC_DIR="${1:?用法: ./scripts/pack.sh <组件目录> [输出zip路径]}"
if [[ ! -d "$SRC_DIR" ]]; then
  echo "错误: 组件目录不存在: $SRC_DIR" >&2
  exit 1
fi

SRC_ABS="$(cd "$SRC_DIR" && pwd)"
OUT_ZIP="${2:-$(basename "$SRC_ABS").zip}"

# 1. 确认根目录存在唯一合法识别清单
MANIFESTS=()
while IFS= read -r -d '' f; do
  MANIFESTS+=("$(basename "$f")")
done < <(find "$SRC_ABS" -maxdepth 1 -type f -name 'sauger.*.json' -print0)

if [[ "${#MANIFESTS[@]}" -ne 1 ]]; then
  echo "错误: $SRC_DIR 根目录必须有且仅有 1 个 sauger.<domain>.json 文件（当前: ${#MANIFESTS[@]}）" >&2
  exit 1
fi

case "${MANIFESTS[0]}" in
  sauger.skill.json|sauger.mcp.json|sauger.runtime.json|sauger.toolchain.json|sauger.workspace.json|sauger.agent.json|sauger.bundle.json)
    ;;
  *)
    echo "错误: 不支持的组件清单文件名: ${MANIFESTS[0]}" >&2
    exit 1
    ;;
esac

# 2. 拒绝符号链接
if find "$SRC_ABS" -type l | grep -q .; then
  echo "错误: 组件目录不允许包含符号链接" >&2
  exit 1
fi

sha256_file() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    python3 -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"
  fi
}

# 3. 生成稳定排序的 checksums.sha256（排除 checksums.sha256 自身及隐藏垃圾文件）
(
  cd "$SRC_ABS"
  rm -f checksums.sha256
  tmp_checksum="$(mktemp)"
  trap 'rm -f "$tmp_checksum"' EXIT
  while IFS= read -r rel; do
    [[ -z "$rel" ]] && continue
    digest="$(sha256_file "$rel")"
    printf '%s  %s\n' "$digest" "$rel" >> "$tmp_checksum"
  done < <(
    LC_ALL=C find . -type f \
      ! -name 'checksums.sha256' \
      ! -name '.DS_Store' \
      ! -name 'Thumbs.db' \
      ! -name '._*' \
      ! -path './.git/*' \
      ! -path '*/.git/*' \
      ! -path './__MACOSX/*' \
      | sed 's|^\./||' \
      | LC_ALL=C sort
  )
  mv "$tmp_checksum" checksums.sha256
  trap - EXIT
)

# 4. 打包为无垃圾文件的标准 ZIP
OUT_DIR="$(dirname "$OUT_ZIP")"
mkdir -p "$OUT_DIR"
ABS_OUT="$(cd "$OUT_DIR" && pwd)/$(basename "$OUT_ZIP")"
rm -f "$ABS_OUT"

if command -v zip >/dev/null 2>&1; then
  (
    cd "$SRC_ABS"
    zip -qr "$ABS_OUT" . \
      -x "*.DS_Store" "__MACOSX/*" "*/__MACOSX/*" ".git/*" "*/.git/*" "Thumbs.db" "*/Thumbs.db" "._*" "*/._*"
  )
else
  python3 - "$SRC_ABS" "$ABS_OUT" <<'PY'
import os, sys, zipfile
from pathlib import Path

root = Path(sys.argv[1])
out = Path(sys.argv[2])
ignore_names = {".DS_Store", "Thumbs.db"}

with zipfile.ZipFile(out, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
    for path in sorted(root.rglob("*"), key=lambda p: p.relative_to(root).as_posix()):
        if not path.is_file():
            continue
        rel = path.relative_to(root)
        parts = rel.parts
        if any(p in (".git", "__MACOSX") for p in parts):
            continue
        if path.name in ignore_names or path.name.startswith("._"):
            continue
        zf.write(path, rel.as_posix())
PY
fi

echo "打包完成: $ABS_OUT"
printf '%s  %s\n' "$(sha256_file "$ABS_OUT")" "$ABS_OUT"
