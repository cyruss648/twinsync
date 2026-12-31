#!/usr/bin/env python3
"""Prepare an AMO submission and verify the signed Zen XPI without network access."""
from __future__ import annotations

import argparse
import base64
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import zipfile

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("extension_versions", HERE / "extension_versions.py")
ext = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ext)
ID = "twinsync@local.invalid"
RELEASES = "https://github.com/cyruss648/twinsync/releases"
FEED_NAME = "zen-updates.json"
FEED = f"{RELEASES}/latest/download/{FEED_NAME}"
MIN_GECKO = "153.0"
BUNDLED = "TwinSync-Zen.xpi"
# Mozilla's production AMO root, not an OS trust-store or user-supplied CA.
# mozilla-firefox/firefox @ 17b72f45ebe39e6fa7839f3abeedad01e197e6b8
# security/manager/ssl/addons-public.pem (PEM bytes, LF)
ROOT_CERT = HERE / "mozilla-addons-public.crt"
ROOT_HASH = "69a98604f9c424d17ede053f68d8265272351aa35d23099b3a8384284309abf0"
META = {"META-INF/manifest.mf", "META-INF/mozilla.sf", "META-INF/mozilla.rsa",
        "META-INF/cose.manifest", "META-INF/cose.sig"}
LIMIT = 1024 * 1024


class PackageError(Exception):
    pass


def require(condition, message):
    if not condition:
        raise PackageError(message)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def validate_manifest(raw, version):
    manifest = ext.parse(raw)
    require(ext.manifest_version("zen", raw) == version, "Zen 扩展版本与登记不符。")
    gecko = manifest["browser_specific_settings"]["gecko"]
    require(gecko.get("id") == ID and gecko.get("update_url") == FEED
            and gecko.get("strict_min_version") == MIN_GECKO, "Zen 扩展的 ID、最低版本或更新地址不符。")


def payload(index):
    version = index.current("zen")
    files = {name: ext.read(ext.ROOT / ext.source_path("zen", name)) for name in ext.FILES}
    require({name: sha(data) for name, data in files.items()} == index.history["zen"][version],
            "扩展文件与登记摘要不同。")
    validate_manifest(files["manifest.json"], version)
    return files


def bundle(index):
    # Fixed metadata and an explicit file list. No runtime markers or local profiles.
    result = io.BytesIO()
    with zipfile.ZipFile(result, "w", compression=zipfile.ZIP_STORED) as archive:
        for name, data in sorted(payload(index).items()):
            entry = zipfile.ZipInfo(name)
            entry.create_system = 3
            entry.external_attr = (stat.S_IFREG | 0o644) << 16
            archive.writestr(entry, data)
    require(len(result.getvalue()) <= LIMIT, "Zen 扩展 ZIP 超出大小限制。")
    return result.getvalue()


def xpi_entries(data, expected):
    require(0 < len(data) <= LIMIT and data.startswith(b"PK\x03\x04"), "Zen XPI 格式或长度异常。")
    files = {}
    try:
        with zipfile.ZipFile(io.BytesIO(data)) as archive:
            require(len(archive.infolist()) == len(expected) and not archive.comment, "Zen XPI 文件数量或注释异常。")
            total = 0
            for entry in archive.infolist():
                name = entry.filename
                total += entry.file_size
                require(entry.orig_filename == name and name in expected and name not in files
                        and not entry.is_dir() and not entry.flag_bits & 1 and not entry.comment
                        and entry.compress_type in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED)
                        and stat.S_IFMT(entry.external_attr >> 16) in (0, stat.S_IFREG)
                        and 0 < entry.file_size <= LIMIT and total <= 4 * LIMIT,
                        "Zen XPI 包含异常路径、重复文件、链接或超出大小限制。")
                files[name] = archive.read(entry)
    except (OSError, ValueError, RuntimeError, EOFError, zipfile.BadZipFile):
        raise PackageError("无法完整读取 Zen XPI。") from None
    require(set(files) == expected, "Zen XPI 缺少必要文件。")
    return files


def openssl():
    # macOS LibreSSL doesn't understand the validity encoding on the AMO root.
    for prefix in ("/opt/homebrew", "/usr/local", "/usr"):
        for path in ("opt/openssl/bin/openssl", "opt/openssl@3/bin/openssl", "bin/openssl"):
            tool = Path(prefix) / path
            if tool.is_file() and os.access(tool, os.X_OK):
                version = command([tool, "version"])
                if re.match(rb"OpenSSL (?:[3-9]|[1-9][0-9]+)\.", version):
                    return tool
    raise PackageError("验证 Zen XPI 需要 OpenSSL 3 或更新版本。")


def command(args):
    # No publisher, signing or network credentials in the verifier's environment.
    try:
        result = subprocess.run(args, capture_output=True, timeout=15, check=False,
                                env={"PATH": "/usr/bin:/bin", "LANG": "C"})
    except (subprocess.TimeoutExpired, OSError):
        raise PackageError("无法启动 XPI 签名核验工具，或核验已超时。") from None
    require(result.returncode == 0, "Mozilla 正式签名或证书链校验失败。")
    return result.stdout


def verify_cms(signature, content):
    require(not ROOT_CERT.is_symlink() and ROOT_CERT.is_file() and sha(ROOT_CERT.read_bytes()) == ROOT_HASH,
            "Mozilla 正式签名根证书与固定摘要不同。")
    tool = openssl()
    with tempfile.TemporaryDirectory(prefix="twinsync-xpi-") as tmp:
        directory = Path(tmp)
        block, signed, leaf = [directory / name for name in ("mozilla.rsa", "mozilla.sf", "signer.crt")]
        block.write_bytes(signature)
        signed.write_bytes(content)
        verified = command([tool, "cms", "-verify", "-inform", "DER", "-in", block, "-binary",
                            "-content", signed, "-CAfile", ROOT_CERT, "-no-CApath", "-no-CAstore",
                            "-purpose", "any", "-signer", leaf])
        require(verified == content and leaf.read_bytes().count(b"BEGIN CERTIFICATE") == 1,
                "Zen XPI 签名摘要或签名者数量不符。")
        subject = command([tool, "x509", "-in", leaf, "-noout", "-subject", "-nameopt", "RFC2253"])
        require(subject.startswith(f"subject=CN={ID},".encode("ascii")), "Mozilla 签名的扩展 ID 与双栖不符。")


def fields(section):
    """Autograph uses simple, short ASCII names for every file in this extension."""
    result = {}
    for line in section.splitlines():
        key, separator, value = line.partition(b": ")
        require(separator and key and value and key not in result, "XPI 签名清单字段无效。")
        result[key] = value
    return result


def encoded_hash(data):
    return base64.b64encode(hashlib.sha256(data).digest())


def verify_manifest(data, entries):
    header, *sections = data.replace(b"\r\n", b"\n").rstrip(b"\n").split(b"\n\n")
    require(header == b"Manifest-Version: 1.0" and len(sections) == len(entries),
            "XPI 签名清单不完整。")
    pending = {key.encode("ascii"): value for key, value in entries.items()}
    for section in sections:
        record = fields(section)
        name = record.get(b"Name")
        require(name in pending and record.get(b"SHA256-Digest") == encoded_hash(pending.pop(name)),
                "XPI 签名清单与文件摘要不一致。")
    require(not pending, "XPI 签名未覆盖全部文件。")


def verify(data, index):
    # The AMO PKCS#7 signature covers the JAR manifest, including COSE metadata.
    # Firefox/Zen independently verifies the browser's complete signature policy.
    version = index.current("zen")
    hashes = index.history["zen"][version]
    contents = xpi_entries(data, set(ext.FILES) | META)
    app = {name: contents.pop(name) for name in ext.FILES}
    require({name: sha(body) for name, body in app.items()} == hashes, "签名 XPI 与对应标签的扩展文件不一致。")
    validate_manifest(app["manifest.json"], version)
    sf = contents.pop("META-INF/mozilla.sf")
    signature = contents.pop("META-INF/mozilla.rsa")
    manifest = contents.pop("META-INF/manifest.mf")
    sf_fields = fields(sf.rstrip(b"\r\n"))
    require(sf_fields.get(b"Signature-Version") == b"1.0"
            and sf_fields.get(b"SHA256-Digest-Manifest") == encoded_hash(manifest), "XPI 的签名文件与清单不符。")
    verify_manifest(contents["META-INF/cose.manifest"], app)
    verify_manifest(manifest, {**app, **contents})
    verify_cms(signature, sf)


def name(version):
    ext.number(version)
    return f"TwinSync-Zen-{version}.xpi"


def update_manifest(tag, version, data):
    require(re.fullmatch(r"v(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}", tag), "Zen 更新标签无效。")
    update = {"version": version, "update_link": f"{RELEASES}/download/{tag}/{name(version)}",
              "update_hash": "sha256:" + sha(data), "applications": {"gecko": {"strict_min_version": MIN_GECKO}}}
    return (json.dumps({"addons": {ID: {"updates": [update]}}}, indent=2, sort_keys=True) + "\n").encode()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("build", "verify"))
    parser.add_argument("path", type=Path)
    args = parser.parse_args()
    index = ext.from_source(lambda name: ext.read(ext.ROOT / name))
    if args.action == "build":
        data = bundle(index)
        with args.path.open("xb") as f:
            f.write(data)
        print("已准备 Zen 非公开签名源包。", index.current("zen"), sha(data))
    else:
        data = ext.read(args.path)
        verify(data, index)
        print("已核对 Mozilla 正式签名、扩展 ID、更新地址及登记的 12 个文件。", index.current("zen"), sha(data))


if __name__ == "__main__":
    try:
        main()
    except (PackageError, ext.ExtensionError) as error:
        sys.exit(str(error))
    except Exception:
        sys.exit("无法构建或核对 Zen 扩展。请检查输入、输出和工具版本。")
