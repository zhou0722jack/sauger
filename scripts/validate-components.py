#!/usr/bin/env python3
"""Standalone validator for Sauger v1 component directories and .zip archives."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import stat
import sys
import urllib.parse
import zipfile
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable, Dict, Iterable, List, Optional, Set, Tuple

MANIFEST_FORMATS: Dict[str, Tuple[str, str]] = {
    "sauger.skill.json": ("skill", "sauger.component.skill/v1"),
    "sauger.mcp.json": ("mcp", "sauger.component.mcp/v1"),
    "sauger.runtime.json": ("runtime", "sauger.component.runtime/v1"),
    "sauger.toolchain.json": ("toolchain", "sauger.component.toolchain/v1"),
    "sauger.workspace.json": ("workspace", "sauger.component.workspace/v1"),
    "sauger.agent.json": ("agent", "sauger.component.agent/v1"),
    "sauger.bundle.json": ("bundle", "sauger.component.bundle/v1"),
}

VALID_HOST_CAPABILITIES: Set[str] = {
    "wasi",
    "wkwebview",
    "libgit2",
    "packager",
    "keychain_sign",
    "live_process",
    "native_dylib_resign",
}

VALID_PERMISSIONS: Set[str] = {
    "workspace_read",
    "workspace_write",
    "network",
    "browser_dom",
    "keychain_sign",
    "simulator_host",
}

VALID_TOOLCHAIN_ROLES: Set[str] = {
    "sdk",
    "wasi_compiler",
    "toolchain_headers",
    "linter",
    "packager",
    "native_dylib",
}

VALID_WORKSPACE_SURFACES: Set[str] = {
    "editor",
    "web_preview",
    "browser",
    "simulator",
}

FORBIDDEN_SECRET_KEYS: Set[str] = {
    "value",
    "secret",
    "token",
    "password",
    "passwd",
    "api_key",
    "apikey",
    "access_token",
    "private_key",
    "bearer",
    "credential",
    "credentials",
}

RESERVED_IDS: Set[str] = {
    "con",
    "prn",
    "aux",
    "nul",
    "components",
    "sauger",
    "builtin",
    "system",
    "default",
}

ID_RE = re.compile(r"^[a-z0-9][a-z0-9._-]{1,62}[a-z0-9]$")
SEMVER_RE = re.compile(
    r"^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)"
    r"(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?"
    r"(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$"
)
ALIAS_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,62}$")
SECRET_KEY_RE = re.compile(r"^[A-Z][A-Z0-9_]{1,63}$")
CHECKSUM_LINE_RE = re.compile(r"^([0-9a-f]{64})  (.+)$")


@dataclass(frozen=True)
class TierLimits:
    max_archive_bytes: int
    max_file_bytes: int
    max_total_bytes: int
    max_entries: int


TIER_LIMITS: Dict[str, TierLimits] = {
    "skill": TierLimits(16 << 20, 4 << 20, 16 << 20, 512),
    "mcp": TierLimits(16 << 20, 4 << 20, 16 << 20, 512),
    "agent": TierLimits(16 << 20, 4 << 20, 16 << 20, 512),
    "workspace": TierLimits(64 << 20, 16 << 20, 64 << 20, 4096),
    "runtime": TierLimits(512 << 20, 256 << 20, 1024 << 20, 100_000),
    "toolchain": TierLimits(512 << 20, 256 << 20, 1024 << 20, 100_000),
    "bundle": TierLimits(512 << 20, 256 << 20, 1024 << 20, 100_000),
}


class ValidationError(Exception):
    pass


def is_ignored_metadata_path(raw: str) -> bool:
    trimmed = raw.strip("/")
    if not trimmed:
        return True
    parts = trimmed.split("/")
    if any(p in ("__MACOSX", ".git") for p in parts):
        return True
    leaf = parts[-1]
    return leaf in (".DS_Store", "Thumbs.db") or leaf.startswith("._")


def sanitize_relative_path(raw: str, *, allow_dir: bool = False) -> str:
    if not isinstance(raw, str) or not raw:
        raise ValidationError(f"非法空路径: {raw!r}")
    if raw.startswith("/") or "\\" in raw or "\x00" in raw or ":" in raw:
        raise ValidationError(f"非法路径（含绝对路径/反斜杠/冒号/空字节）: {raw!r}")
    if any(ord(ch) < 32 or ord(ch) == 127 for ch in raw):
        raise ValidationError(f"路径包含控制字符: {raw!r}")
    stripped = raw[:-1] if (allow_dir and raw.endswith("/")) else raw
    if not stripped or stripped.endswith("/"):
        raise ValidationError(f"路径格式无效: {raw!r}")
    parts = stripped.split("/")
    for part in parts:
        if not part or part in (".", ".."):
            raise ValidationError(f"检测到路径穿越或空路径段: {raw!r}")
    return "/".join(parts)


def validate_https_url(raw: str, field_name: str) -> urllib.parse.SplitResult:
    if not isinstance(raw, str) or not raw.strip() or raw != raw.strip():
        raise ValidationError(f"{field_name} 必须为无前后空白的非空 HTTPS URL")
    if any(ord(ch) < 32 or ord(ch) == 127 or ch.isspace() for ch in raw):
        raise ValidationError(f"{field_name} 包含非法空白或控制字符")
    parsed = urllib.parse.urlsplit(raw)
    if parsed.scheme.lower() != "https" or not parsed.hostname:
        raise ValidationError(f"{field_name} 必须使用 HTTPS 并包含有效主机名: {raw}")
    if parsed.username is not None or parsed.password is not None:
        raise ValidationError(f"{field_name} 禁止包含用户名或密码（userinfo）")
    return parsed


def check_no_plaintext_secret_keys(obj: Any, path: str = "$") -> None:
    if isinstance(obj, dict):
        for k, v in obj.items():
            kl = str(k).lower()
            if kl in FORBIDDEN_SECRET_KEYS:
                raise ValidationError(f"清单禁止包含明文密钥字段 {path}.{k}")
            check_no_plaintext_secret_keys(v, f"{path}.{k}")
    elif isinstance(obj, list):
        for idx, item in enumerate(obj):
            check_no_plaintext_secret_keys(item, f"{path}[{idx}]")


class FileTree:
    """Uniform read-only view over a normalized directory or ZIP archive."""

    def __init__(
        self,
        label: str,
        files: Dict[str, int],
        reader: Callable[[str], bytes],
        archive_bytes: int,
    ) -> None:
        self.label = label
        self.files = files  # normalized POSIX path -> byte size
        self._reader = reader
        self.archive_bytes = archive_bytes
        self.dirs: Set[str] = set()
        for rel in files:
            parts = rel.split("/")
            for i in range(1, len(parts)):
                self.dirs.add("/".join(parts[:i]))

    def has_file(self, rel: str) -> bool:
        return rel in self.files

    def has_dir(self, rel: str) -> bool:
        return rel in self.dirs

    def has_path(self, rel: str) -> bool:
        return self.has_file(rel) or self.has_dir(rel)

    def read_bytes(self, rel: str) -> bytes:
        return self._reader(rel)

    def subtree(self, prefix: str) -> "FileTree":
        pfx = prefix.rstrip("/") + "/"
        sub_files = {
            rel[len(pfx):]: sz
            for rel, sz in self.files.items()
            if rel.startswith(pfx)
        }
        return FileTree(
            label=f"{self.label}:{prefix}",
            files=sub_files,
            reader=lambda rel: self._reader(pfx + rel),
            archive_bytes=sum(sub_files.values()),
        )


def load_directory_tree(root: Path) -> FileTree:
    if not root.is_dir():
        raise ValidationError(f"目录不存在: {root}")
    files: Dict[str, int] = {}
    seen_lower: Set[str] = set()
    total = 0
    for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
        dp = Path(dirpath)
        # Check symlinked directories before descending
        kept_dirs = []
        for d in dirnames:
            full = dp / d
            if full.is_symlink():
                raise ValidationError(f"组件目录不允许包含符号链接: {full.relative_to(root)}")
            rel_d = full.relative_to(root).as_posix()
            if is_ignored_metadata_path(rel_d):
                continue
            kept_dirs.append(d)
        dirnames[:] = kept_dirs

        for fn in filenames:
            full = dp / fn
            if full.is_symlink():
                raise ValidationError(f"组件目录不允许包含符号链接: {full.relative_to(root)}")
            rel = full.relative_to(root).as_posix()
            if is_ignored_metadata_path(rel):
                continue
            clean = sanitize_relative_path(rel)
            if clean.lower() in seen_lower:
                raise ValidationError(f"存在大小写冲突的重复路径: {clean}")
            seen_lower.add(clean.lower())
            st = full.lstat()
            if not stat.S_ISREG(st.st_mode):
                raise ValidationError(f"不支持的特殊文件: {clean}")
            files[clean] = st.st_size
            total += st.st_size

    return FileTree(
        label=str(root),
        files=files,
        reader=lambda rel: (root / rel).read_bytes(),
        archive_bytes=total,
    )


def load_zip_tree(archive_path: Path) -> Tuple[FileTree, zipfile.ZipFile]:
    if not archive_path.is_file():
        raise ValidationError(f"ZIP 文件不存在: {archive_path}")
    archive_size = archive_path.stat().st_size
    if archive_size < 22 or archive_size > (512 << 20):
        raise ValidationError(f"ZIP 大小无效或超过 512 MiB 上限: {archive_size}")

    try:
        zf = zipfile.ZipFile(archive_path, "r")
    except zipfile.BadZipFile as exc:
        raise ValidationError(f"无效的 ZIP 文件: {exc}") from exc

    raw_files: Dict[str, Tuple[str, int]] = {}  # sanitized -> (original zip name, uncompressed size)
    seen_lower: Set[str] = set()
    dir_paths: Set[str] = set()

    for info in zf.infolist():
        if is_ignored_metadata_path(info.filename):
            continue
        if info.flag_bits & 0x1:
            zf.close()
            raise ValidationError(f"不支持加密 ZIP 条目: {info.filename}")
        if info.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED):
            zf.close()
            raise ValidationError(f"不支持的压缩算法 ({info.compress_type}): {info.filename}")

        unix_mode = (info.external_attr >> 16) & 0o177777
        file_type = unix_mode & 0o170000
        if file_type == 0o120000:
            zf.close()
            raise ValidationError(f"组件包禁止包含符号链接: {info.filename}")
        if file_type in (0o010000, 0o020000, 0o060000, 0o140000):
            zf.close()
            raise ValidationError(f"组件包禁止包含特殊设备文件: {info.filename}")

        is_dir = info.is_dir() or file_type == 0o040000
        clean = sanitize_relative_path(info.filename, allow_dir=is_dir)
        if is_dir:
            dir_paths.add(clean.lower())
            continue
        if clean.lower() in seen_lower:
            zf.close()
            raise ValidationError(f"ZIP 包含重复路径: {clean}")
        seen_lower.add(clean.lower())
        raw_files[clean] = (info.filename, info.file_size)

    # Check file/dir conflict
    for p in seen_lower:
        parts = p.split("/")
        for i in range(1, len(parts)):
            if "/".join(parts[:i]) in seen_lower:
                zf.close()
                raise ValidationError(f"ZIP 存在文件与目录路径冲突: {p}")

    # Strip single top-level wrapper folder when all files share one leading folder
    stripped_files: Dict[str, int] = {}
    name_map: Dict[str, str] = {}
    if raw_files:
        first_segments = {p.split("/")[0] for p in raw_files}
        all_nested = all("/" in p for p in raw_files)
        if len(first_segments) == 1 and all_nested:
            wrapper = next(iter(first_segments)) + "/"
            for clean, (orig, sz) in raw_files.items():
                rel = clean[len(wrapper):]
                stripped_files[rel] = sz
                name_map[rel] = orig
        else:
            for clean, (orig, sz) in raw_files.items():
                stripped_files[clean] = sz
                name_map[clean] = orig

    tree = FileTree(
        label=str(archive_path),
        files=stripped_files,
        reader=lambda rel: zf.read(name_map[rel]),
        archive_bytes=archive_size,
    )
    return tree, zf


def validate_manifest_and_tree(
    tree: FileTree,
    *,
    is_zip: bool,
    allow_bundle: bool = True,
) -> Dict[str, Any]:
    root_manifests = sorted(
        rel for rel in tree.files
        if "/" not in rel and rel.startswith("sauger.") and rel.endswith(".json")
    )
    if len(root_manifests) == 0:
        raise ValidationError(f"{tree.label}: 根目录未找到 sauger.<domain>.json 识别清单")
    if len(root_manifests) > 1:
        raise ValidationError(
            f"{tree.label}: 根目录存在多个组件识别文件（禁止混合）: {', '.join(root_manifests)}"
        )

    manifest_name = root_manifests[0]
    if manifest_name not in MANIFEST_FORMATS:
        raise ValidationError(f"{tree.label}: 不支持的清单文件名: {manifest_name}")

    domain, expected_format = MANIFEST_FORMATS[manifest_name]
    if domain == "bundle" and not allow_bundle:
        raise ValidationError(f"{tree.label}: 禁止在 Bundle 内部嵌套 Bundle")

    # Enforce tiered limits
    limits = TIER_LIMITS[domain]
    if is_zip and tree.archive_bytes > limits.max_archive_bytes:
        raise ValidationError(
            f"{tree.label}: 归档体积 {tree.archive_bytes} 超过 {domain} 上限 {limits.max_archive_bytes}"
        )
    if len(tree.files) > limits.max_entries:
        raise ValidationError(
            f"{tree.label}: 条目数 {len(tree.files)} 超过 {domain} 上限 {limits.max_entries}"
        )
    total_uncompressed = 0
    for rel, sz in tree.files.items():
        if sz > limits.max_file_bytes:
            raise ValidationError(
                f"{tree.label}: 文件 {rel} ({sz} B) 超过单文件上限 {limits.max_file_bytes}"
            )
        total_uncompressed += sz
    if total_uncompressed > limits.max_total_bytes:
        raise ValidationError(
            f"{tree.label}: 解包总大小 {total_uncompressed} 超过上限 {limits.max_total_bytes}"
        )

    try:
        raw_manifest = tree.read_bytes(manifest_name)
        data = json.loads(raw_manifest.decode("utf-8"))
    except Exception as exc:
        raise ValidationError(f"{tree.label}: 无法解析 {manifest_name}: {exc}") from exc

    if not isinstance(data, dict):
        raise ValidationError(f"{tree.label}: {manifest_name} 顶层必须是 JSON 对象")

    check_no_plaintext_secret_keys(data)

    # Common header checks
    if data.get("format") != expected_format:
        raise ValidationError(
            f"{tree.label}: format 不匹配（期望 {expected_format!r}，实际 {data.get('format')!r}）"
        )

    cid = data.get("id")
    if not isinstance(cid, str) or not ID_RE.match(cid) or cid in RESERVED_IDS or ".." in cid:
        raise ValidationError(f"{tree.label}: 非法组件 id: {cid!r}")

    name = data.get("name")
    if not isinstance(name, str) or not name.strip() or len(name) > 120:
        raise ValidationError(f"{tree.label}: name 必须为非空字符串（≤120 字符）")

    version = data.get("version")
    if not isinstance(version, str) or not SEMVER_RE.match(version):
        raise ValidationError(f"{tree.label}: version 不是合法 SemVer: {version!r}")

    summary = data.get("summary")
    if not isinstance(summary, str) or not summary.strip() or len(summary) > 160:
        raise ValidationError(f"{tree.label}: summary 必须为非空字符串（≤160 字符）")

    min_ver = data.get("min_sauger_version")
    if not isinstance(min_ver, str) or not SEMVER_RE.match(min_ver):
        raise ValidationError(f"{tree.label}: min_sauger_version 不是合法 SemVer: {min_ver!r}")

    if "homepage" in data and data["homepage"] is not None:
        validate_https_url(data["homepage"], f"{tree.label}: homepage")

    requires_host = data.get("requires_host", [])
    if not isinstance(requires_host, list) or not all(isinstance(x, str) for x in requires_host):
        raise ValidationError(f"{tree.label}: requires_host 必须是字符串数组")
    bad_host = [x for x in requires_host if x not in VALID_HOST_CAPABILITIES]
    if bad_host:
        raise ValidationError(f"{tree.label}: requires_host 包含非法能力: {bad_host}")

    permissions = data.get("permissions", [])
    if not isinstance(permissions, list) or not all(isinstance(x, str) for x in permissions):
        raise ValidationError(f"{tree.label}: permissions 必须是字符串数组")
    bad_perms = [x for x in permissions if x not in VALID_PERMISSIONS]
    if bad_perms:
        raise ValidationError(f"{tree.label}: permissions 包含非法权限: {bad_perms}")

    dependencies = data.get("dependencies", [])
    if not isinstance(dependencies, list) or not all(isinstance(x, str) and ID_RE.match(x) for x in dependencies):
        raise ValidationError(f"{tree.label}: dependencies 必须是合法组件 id 数组")

    secrets = data.get("secrets", [])
    if not isinstance(secrets, list):
        raise ValidationError(f"{tree.label}: secrets 必须是数组")
    declared_secret_keys: Set[str] = set()
    for idx, sec in enumerate(secrets):
        if not isinstance(sec, dict):
            raise ValidationError(f"{tree.label}: secrets[{idx}] 必须是对象")
        allowed_sec_fields = {"key", "label", "required"}
        extra = set(sec.keys()) - allowed_sec_fields
        if extra:
            raise ValidationError(f"{tree.label}: secrets[{idx}] 包含不允许的字段: {sorted(extra)}")
        skey = sec.get("key")
        slabel = sec.get("label")
        sreq = sec.get("required", True)
        if not isinstance(skey, str) or not SECRET_KEY_RE.match(skey):
            raise ValidationError(f"{tree.label}: secrets[{idx}].key 非法: {skey!r}")
        if not isinstance(slabel, str) or not slabel.strip():
            raise ValidationError(f"{tree.label}: secrets[{idx}].label 不能为空")
        if not isinstance(sreq, bool):
            raise ValidationError(f"{tree.label}: secrets[{idx}].required 必须为布尔值")
        declared_secret_keys.add(skey)

    # Checksums verification (when declared or present)
    checksums_path = data.get("checksums")
    if checksums_path is not None:
        clean_cs = sanitize_relative_path(checksums_path)
        if not tree.has_file(clean_cs):
            raise ValidationError(f"{tree.label}: 声明的校验和文件不存在: {clean_cs}")
        verify_checksums(tree, clean_cs)
    elif tree.has_file("checksums.sha256"):
        verify_checksums(tree, "checksums.sha256")

    # Domain-specific payload validation
    payload = data.get(domain)
    if not isinstance(payload, dict):
        raise ValidationError(f"{tree.label}: 缺少 {domain} 专属配置对象")

    if domain == "skill":
        validate_skill_payload(tree, payload)
    elif domain == "mcp":
        validate_mcp_payload(tree, payload, requires_host, permissions, declared_secret_keys)
    elif domain == "runtime":
        validate_runtime_payload(tree, payload, requires_host)
    elif domain == "toolchain":
        validate_toolchain_payload(tree, payload, requires_host)
    elif domain == "workspace":
        validate_workspace_payload(tree, payload)
    elif domain == "agent":
        validate_agent_payload(tree, payload)
    elif domain == "bundle":
        validate_bundle_payload(tree, payload, is_zip=is_zip)

    return {
        "target": tree.label,
        "domain": domain,
        "id": cid,
        "version": version,
        "files": len(tree.files),
    }


def verify_checksums(tree: FileTree, checksums_rel: str) -> None:
    try:
        text = tree.read_bytes(checksums_rel).decode("utf-8")
    except Exception as exc:
        raise ValidationError(f"{tree.label}: 无法读取 {checksums_rel}: {exc}") from exc

    listed: Dict[str, str] = {}
    for lineno, raw_line in enumerate(text.splitlines(), start=1):
        line = raw_line.strip()
        if not line:
            continue
        m = CHECKSUM_LINE_RE.match(raw_line.rstrip("\r\n"))
        if not m:
            raise ValidationError(f"{tree.label}: {checksums_rel}:{lineno} 格式无效（需 `<64hex>  <path>`）")
        digest, rel = m.group(1), sanitize_relative_path(m.group(2))
        if rel == checksums_rel:
            raise ValidationError(f"{tree.label}: {checksums_rel} 不应包含自身")
        if rel in listed:
            raise ValidationError(f"{tree.label}: {checksums_rel} 存在重复条目: {rel}")
        listed[rel] = digest

    expected_files = {rel for rel in tree.files if rel != checksums_rel}
    missing_from_tree = sorted(set(listed.keys()) - expected_files)
    unlisted_in_checksums = sorted(expected_files - set(listed.keys()))
    if missing_from_tree:
        raise ValidationError(f"{tree.label}: checksums 声明的文件缺失: {', '.join(missing_from_tree[:5])}")
    if unlisted_in_checksums:
        raise ValidationError(f"{tree.label}: 存在未纳入 checksums 的文件: {', '.join(unlisted_in_checksums[:5])}")

    for rel, expected_hex in listed.items():
        actual_hex = hashlib.sha256(tree.read_bytes(rel)).hexdigest()
        if actual_hex != expected_hex:
            raise ValidationError(
                f"{tree.label}: 文件 SHA-256 校验失败: {rel}（期望 {expected_hex[:12]}…，实际 {actual_hex[:12]}…）"
            )


def require_file(tree: FileTree, raw: Any, field_name: str) -> str:
    rel = sanitize_relative_path(raw)
    if not tree.has_file(rel):
        raise ValidationError(f"{tree.label}: {field_name} 指向的文件不存在: {rel}")
    return rel


def validate_skill_payload(tree: FileTree, payload: Dict[str, Any]) -> None:
    require_file(tree, payload.get("entry"), "skill.entry")
    for ref in payload.get("references", []):
        require_file(tree, ref, "skill.references")
    for tpl in payload.get("templates", []):
        if not isinstance(tpl, dict):
            raise ValidationError(f"{tree.label}: skill.templates 条目必须为对象")
        path = sanitize_relative_path(tpl.get("path"))
        if not tree.has_path(path):
            raise ValidationError(f"{tree.label}: skill.templates 路径不存在: {path}")


def validate_mcp_payload(
    tree: FileTree,
    payload: Dict[str, Any],
    requires_host: List[str],
    permissions: List[str],
    declared_secrets: Set[str],
) -> None:
    alias = payload.get("alias")
    if not isinstance(alias, str) or not ALIAS_RE.match(alias):
        raise ValidationError(f"{tree.label}: mcp.alias 非法: {alias!r}")
    transport = payload.get("transport")
    if transport not in ("streamable_http", "wasi", "js"):
        raise ValidationError(f"{tree.label}: 不支持的 mcp.transport: {transport!r}")
    if transport == "streamable_http":
        parsed = validate_https_url(payload.get("endpoint"), f"{tree.label}: mcp.endpoint")
        if "network" not in permissions:
            raise ValidationError(f"{tree.label}: streamable_http MCP 必须声明 network 权限")
        allowed_hosts = payload.get("allowed_hosts")
        if allowed_hosts is not None:
            if not isinstance(allowed_hosts, list) or not all(isinstance(h, str) and h for h in allowed_hosts):
                raise ValidationError(f"{tree.label}: mcp.allowed_hosts 必须是非空主机名数组")
            if parsed.hostname.lower() not in {h.lower() for h in allowed_hosts}:
                raise ValidationError(f"{tree.label}: mcp.endpoint 主机 {parsed.hostname} 未列在 allowed_hosts 中")
        auth = payload.get("auth")
        if auth is not None:
            if not isinstance(auth, dict):
                raise ValidationError(f"{tree.label}: mcp.auth 必须是对象")
            atype = auth.get("type")
            if atype not in ("none", "bearer", "header"):
                raise ValidationError(f"{tree.label}: 不支持的 mcp.auth.type: {atype!r}")
            if atype in ("bearer", "header"):
                sk = auth.get("secret_key")
                if not isinstance(sk, str) or sk not in declared_secrets:
                    raise ValidationError(f"{tree.label}: mcp.auth.secret_key ({sk!r}) 必须在 secrets 中声明")
    else:
        entry = require_file(tree, payload.get("entry"), "mcp.entry")
        if transport == "wasi":
            if "wasi" not in requires_host:
                raise ValidationError(f"{tree.label}: wasi MCP 必须在 requires_host 中声明 wasi")
            if entry.endswith(".wasm") and not tree.read_bytes(entry).startswith(b"\x00asm"):
                raise ValidationError(f"{tree.label}: {entry} 不是有效的 WebAssembly 二进制（缺少 \\0asm 魔数）")


def validate_runtime_payload(tree: FileTree, payload: Dict[str, Any], requires_host: List[str]) -> None:
    lang = payload.get("language")
    engine = payload.get("engine")
    if not isinstance(lang, str) or not lang.strip():
        raise ValidationError(f"{tree.label}: runtime.language 不能为空")
    if engine not in ("wasi", "js"):
        raise ValidationError(f"{tree.label}: runtime.engine 仅支持 wasi 或 js")
    if engine == "wasi" and "wasi" not in requires_host:
        raise ValidationError(f"{tree.label}: wasi runtime 必须在 requires_host 中声明 wasi")
    wasm_path = require_file(tree, payload.get("wasm"), "runtime.wasm")
    if engine == "wasi":
        header = tree.read_bytes(wasm_path)[:4]
        if header != b"\x00asm":
            raise ValidationError(f"{tree.label}: {wasm_path} 缺少 WebAssembly 魔数 (\\x00asm)")
    if payload.get("sysroot") is not None:
        require_file(tree, payload["sysroot"], "runtime.sysroot")
    cmds = payload.get("commands")
    if not isinstance(cmds, list) or not cmds or not all(isinstance(c, str) and c for c in cmds):
        raise ValidationError(f"{tree.label}: runtime.commands 必须是非空字符串数组")


def validate_toolchain_payload(tree: FileTree, payload: Dict[str, Any], requires_host: List[str]) -> None:
    role = payload.get("role")
    if role not in VALID_TOOLCHAIN_ROLES:
        raise ValidationError(f"{tree.label}: 不支持的 toolchain.role: {role!r}")
    if role == "wasi_compiler":
        if "wasi" not in requires_host:
            raise ValidationError(f"{tree.label}: wasi_compiler 必须在 requires_host 中声明 wasi")
        require_file(tree, payload.get("compiler_wasm"), "toolchain.compiler_wasm")
        if payload.get("linker_wasm") is not None:
            require_file(tree, payload["linker_wasm"], "toolchain.linker_wasm")
        if payload.get("sysroot") is not None:
            require_file(tree, payload["sysroot"], "toolchain.sysroot")
    elif role == "packager":
        if payload.get("info_plist_template") is not None:
            require_file(tree, payload["info_plist_template"], "toolchain.info_plist_template")
        if payload.get("entitlements_template") is not None:
            require_file(tree, payload["entitlements_template"], "toolchain.entitlements_template")
    elif role == "linter":
        require_file(tree, payload.get("entry"), "toolchain.entry")
    elif role == "native_dylib":
        if not {"keychain_sign", "native_dylib_resign"}.issubset(set(requires_host)):
            raise ValidationError(
                f"{tree.label}: native_dylib 工具链必须在 requires_host 中声明 keychain_sign 和 native_dylib_resign"
            )
        libraries = payload.get("libraries")
        dylibs = payload.get("dylibs")
        if libraries is not None and not isinstance(libraries, list):
            raise ValidationError(f"{tree.label}: toolchain.libraries 必须是字符串数组")
        if dylibs is not None and not isinstance(dylibs, list):
            raise ValidationError(f"{tree.label}: toolchain.dylibs 必须是字符串数组")
        effective_libs = libraries if libraries else (dylibs or [])
        if not effective_libs:
            raise ValidationError(f"{tree.label}: native_dylib 必须声明非空 libraries（或 dylibs）列表")
        for lib in (libraries or []):
            require_file(tree, lib, "toolchain.libraries")
        for d in (dylibs or []):
            require_file(tree, d, "toolchain.dylibs")
        if payload.get("native_toolchain") is not None:
            nt_dir = sanitize_relative_path(payload["native_toolchain"])
            if not tree.has_dir(nt_dir):
                raise ValidationError(f"{tree.label}: toolchain.native_toolchain 目录不存在: {nt_dir}")
    elif role == "sdk":
        if payload.get("sdk_settings") is not None:
            require_file(tree, payload["sdk_settings"], "toolchain.sdk_settings")


def validate_workspace_payload(tree: FileTree, payload: Dict[str, Any]) -> None:
    surface = payload.get("surface")
    if surface not in VALID_WORKSPACE_SURFACES:
        raise ValidationError(f"{tree.label}: 不支持的 workspace.surface: {surface!r}")
    for script in payload.get("userscripts", []):
        if not isinstance(script, dict):
            raise ValidationError(f"{tree.label}: workspace.userscripts 条目必须为对象")
        require_file(tree, script.get("entry"), "workspace.userscripts.entry")
    for tool in payload.get("tools", []):
        if not isinstance(tool, dict):
            raise ValidationError(f"{tree.label}: workspace.tools 条目必须为对象")
        require_file(tree, tool.get("script"), "workspace.tools.script")
    if payload.get("devices_file") is not None:
        dev_path = require_file(tree, payload["devices_file"], "workspace.devices_file")
        try:
            json.loads(tree.read_bytes(dev_path).decode("utf-8"))
        except Exception as exc:
            raise ValidationError(f"{tree.label}: {dev_path} 不是合法 JSON: {exc}") from exc
    for grammar in payload.get("grammars", []):
        if isinstance(grammar, dict) and grammar.get("path") is not None:
            require_file(tree, grammar["path"], "workspace.grammars.path")
    for asset in payload.get("frontend_assets", []):
        require_file(tree, asset, "workspace.frontend_assets")


def validate_agent_payload(tree: FileTree, payload: Dict[str, Any]) -> None:
    require_file(tree, payload.get("soul"), "agent.soul")
    policy = payload.get("default_policy")
    if policy is not None:
        if not isinstance(policy, dict):
            raise ValidationError(f"{tree.label}: agent.default_policy 必须是对象")
        if policy.get("can_write") is True or policy.get("can_delegate") is True:
            raise ValidationError(f"{tree.label}: agent.default_policy 不允许默认开启 can_write 或 can_delegate")
        conns = policy.get("connectors", [])
        if not isinstance(conns, list) or len(conns) > 0:
            raise ValidationError(f"{tree.label}: agent.default_policy.connectors 默认必须为空数组")
    for comp in payload.get("recommended_components", []):
        if not isinstance(comp, str) or not ID_RE.match(comp):
            raise ValidationError(f"{tree.label}: agent.recommended_components 包含非法 id: {comp!r}")


def validate_bundle_payload(tree: FileTree, payload: Dict[str, Any], *, is_zip: bool) -> None:
    components = payload.get("components")
    if not isinstance(components, list) or not components:
        raise ValidationError(f"{tree.label}: bundle.components 必须为非空数组")
    seen_ids: Set[str] = set()
    for idx, item in enumerate(components):
        if not isinstance(item, dict):
            raise ValidationError(f"{tree.label}: bundle.components[{idx}] 必须是对象")
        sub_path = sanitize_relative_path(item.get("path"))
        if not tree.has_dir(sub_path):
            raise ValidationError(f"{tree.label}: bundle 子组件目录不存在: {sub_path}")
        sub_tree = tree.subtree(sub_path)
        res = validate_manifest_and_tree(sub_tree, is_zip=is_zip, allow_bundle=False)
        if res["id"] in seen_ids:
            raise ValidationError(f"{tree.label}: bundle 内存在重复子组件 id: {res['id']}")
        seen_ids.add(res["id"])


def validate_target(target: Path) -> Dict[str, Any]:
    if target.is_dir():
        tree = load_directory_tree(target)
        return validate_manifest_and_tree(tree, is_zip=False, allow_bundle=True)
    if target.is_file() and target.suffix.lower() == ".zip":
        tree, zf = load_zip_tree(target)
        try:
            return validate_manifest_and_tree(tree, is_zip=True, allow_bundle=True)
        finally:
            zf.close()
    raise ValidationError(f"目标必须是组件目录或 .zip 文件: {target}")


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Validate Sauger v1 component directories and ZIP archives.")
    parser.add_argument("targets", nargs="+", help="Component directories or .zip files to validate")
    args = parser.parse_args(argv)

    failures = 0
    for raw in args.targets:
        path = Path(raw)
        try:
            info = validate_target(path)
            print(f"[OK]   {info['domain']:9s} {info['id']}@{info['version']} ({info['files']} files) <- {raw}")
        except ValidationError as exc:
            failures += 1
            print(f"[FAIL] {raw}: {exc}", file=sys.stderr)
        except Exception as exc:
            failures += 1
            print(f"[FAIL] {raw}: 未预期错误: {exc}", file=sys.stderr)

    if failures:
        print(f"\n校验失败: {failures}/{len(args.targets)} 项未通过", file=sys.stderr)
        return 1
    print(f"\n全部通过: {len(args.targets)}/{len(args.targets)} 项校验成功")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
