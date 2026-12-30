#!/usr/bin/env python3
"""Register unpacked extension releases and check their source or packaged files offline."""
from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1] / "Extensions"
SIDES = ("chrome", "zen")
FILES = ("manifest.json", "background.js", "bookmarks.js", "bridge.js", "fill.js",
         "popup.html", "popup.css", "popup.js", "icon16.png", "icon32.png", "icon48.png", "icon128.png")
LEDGER = "versions.json"
LIMIT = 2 * 1024 * 1024
# Both published packages predate versions.json. Each pin covers the two sets of
# twelve hashes from the original ZIP, cross-checked byte for byte with its tag.
LEGACY = {
    "1.0.1": "57e089267091c4af7520a8aedff622f5ea1212834b2180a2d55272b0f68444d5",
    "1.0.2": "a52cbdc64e6230d84880e430719e15d0fee543036df92096b084df2c09408fe0",
}


class ExtensionError(Exception):
    pass


def require(condition, message):
    if not condition:
        raise ExtensionError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def parse(data):
    def unique(pairs):
        result = dict(pairs)
        require(len(result) == len(pairs), "扩展 JSON 含有重复字段。")
        return result
    try:
        result = json.loads(data.decode("utf-8"), object_pairs_hook=unique)
    except (ValueError, RecursionError):
        raise ExtensionError("扩展清单或版本记录不是有效的 UTF-8 JSON。") from None
    require(type(result) is dict, "扩展 JSON 顶层必须是对象。")
    return result


def number(version):
    require(isinstance(version, str) and
            re.fullmatch(r"(?:0|[1-9][0-9]{0,4})(?:\.(?:0|[1-9][0-9]{0,4})){2}", version),
            "扩展版本须使用三段十进制整数，不能带前导零。")
    parts = tuple(map(int, version.split(".")))
    require(max(parts) <= 65535 and any(parts), "扩展版本各段须在 0 至 65535 范围内，且不能全为 0。")
    return parts


def manifest_version(side, data):
    obj = parse(data)
    version = obj.get("version")
    number(version)
    background = obj.get("background")
    error = f"{side} 扩展清单、浏览器身份或入口不符。"
    require(type(obj.get("manifest_version")) is int and obj["manifest_version"] == 3 and
            isinstance(background, dict) and background.get("type") == "module" and
            isinstance(obj.get("action"), dict) and obj["action"].get("default_popup") == "popup.html", error)
    if side == "chrome":
        try:
            public = base64.b64decode(obj.get("key", ""), validate=True)
        except (ValueError, TypeError):
            raise ExtensionError(error) from None
        origin = "".join("abcdefghijklmnop"[int(d, 16)] for d in digest(public)[:32])
        require(origin == "cdepbemdkgnfbhidehjjnniallokpgdi" and
                background.get("service_worker") == "background.js" and "scripts" not in background and
                "browser_specific_settings" not in obj, error)
    else:
        settings = obj.get("browser_specific_settings")
        require(isinstance(settings, dict) and isinstance(settings.get("gecko"), dict) and
                settings["gecko"].get("id") == "twinsync@local.invalid" and
                background.get("scripts") == ["background.js"] and "service_worker" not in background, error)
    return version


def read(path):
    require(path.is_file() and not path.is_symlink() and 0 < path.stat().st_size <= LIMIT,
            "缺少扩展文件，或文件类型、长度异常。")
    return path.read_bytes()


def source_path(side, name):
    return (side if name == "manifest.json" else "shared") + "/" + name


def snapshot(reader):
    """Exactly the twelve installed files per browser, including the original JSON bytes."""
    current = {}
    for side in SIDES:
        hashes = {}
        for name in FILES:
            data = reader(side, name)
            require(0 < len(data) <= LIMIT, "扩展文件为空或超出大小限制。")
            if name == "manifest.json":
                version = manifest_version(side, data)
            hashes[name] = digest(data)
        current[side] = (version, hashes)
    return current


def check_legacy(history, version):
    require(version in LEGACY and all(version in history[s] for s in SIDES),
            "缺少已发布的扩展版本记录。")
    original = {s: history[s][version] for s in SIDES}
    canonical = json.dumps(original, sort_keys=True, separators=(",", ":")).encode()
    require(digest(canonical) == LEGACY[version], f"扩展 {version} 的历史摘要与原始发行包不同。")


class Index:
    def __init__(self, raw, *, legacy=None):
        self.raw = raw
        if legacy is not None:
            # The early packages shipped this single version, without versions.json.
            version, current = legacy
            self.history = {side: {v: h} for side, (v, h) in current.items()}
            check_legacy(self.history, version)
            return
        history = parse(raw)
        require(set(history) == set(SIDES), "版本记录必须且只能包含 chrome 和 zen。")
        for side in SIDES:
            require(isinstance(history[side], dict) and history[side], f"{side} 缺少版本记录。")
            for version, files in history[side].items():
                number(version)
                require(isinstance(files, dict) and set(files) == set(FILES) and
                        all(isinstance(h, str) and re.fullmatch("[0-9a-f]{64}", h) for h in files.values()),
                        f"{side} {version} 的文件集合或 SHA-256 摘要不完整。")
        for version in LEGACY:
            check_legacy(history, version)
        self.history = history

    def current(self, side):
        return max(self.history[side], key=number)

    def bind(self, current):
        for side, (version, hashes) in current.items():
            require(self.current(side) == version,
                    f"{side} {version} 未登记或不是最新扩展版本。请核对清单并执行 extension_versions.py record。")
            require(self.history[side][version] == hashes,
                    f"{side} {version} 已登记但内容变化。请提高对应扩展的版本，不能改写旧摘要。")
        return self

    def extends(self, older):
        for side in SIDES:
            history = self.history[side]
            require(all(history.get(v) == h for v, h in older.history[side].items()),
                    f"{side} 已发布的扩展记录被删除或改写。")

    def check_successor(self, older):
        self.extends(older)
        for side in SIDES:
            allowed = set(older.history[side]) | set(LEGACY) | {self.current(side)}
            require(set(self.history[side]) == allowed,
                    f"{side} 出现未经上一正式版或本次扩展文件证实的历史版本。")


def from_source(reader, *, legacy=None):
    current = snapshot(lambda side, name: reader(source_path(side, name)))
    if legacy is not None:
        return Index(None, legacy=(legacy, current))
    return Index(reader(LEDGER)).bind(current)


def check_bundle(root, expected):
    names = set(SIDES)
    if expected.raw is not None:
        names.add(LEDGER)
    require(root.is_dir() and not root.is_symlink() and {p.name for p in root.iterdir()} == names,
            "安装包的扩展目录缺失或包含额外项目。")
    for side in SIDES:
        directory = root / side
        require(directory.is_dir() and not directory.is_symlink() and
                {p.name for p in directory.iterdir()} == set(FILES),
                f"安装包中的 {side} 文件集合不完整。")
    if expected.raw is not None:
        require(read(root / LEDGER) == expected.raw, "安装包中的版本记录与源码不一致。")
    expected.bind(snapshot(lambda side, name: read(root / side / name)))


def record(root):
    """Advance either or both manifests in one validated, atomic replacement."""
    path = root / LEDGER
    previous = Index(read(path))
    current = snapshot(lambda side, name: read(root / source_path(side, name)))
    history = {side: dict(versions) for side, versions in previous.history.items()}
    for side, (version, hashes) in current.items():
        if version in history[side]:
            require(history[side][version] == hashes,
                    f"{side} {version} 内容变化，拒绝覆盖。请先提高对应 manifest.json 的版本。")
        else:
            require(number(version) > number(previous.current(side)), f"{side} 版本不能倒退。")
            history[side][version] = hashes
    raw = (json.dumps(history, indent=2, sort_keys=True) + "\n").encode()
    updated = Index(raw).bind(current)
    updated.extends(previous)
    if history == previous.history:
        return previous
    require(len(raw) <= LIMIT, "版本记录超出大小限制。")
    with tempfile.NamedTemporaryFile(dir=root, prefix=".versions-", delete=False) as staged:
        temporary = Path(staged.name)
        try:
            staged.write(raw)
            staged.flush()
            os.fchmod(staged.fileno(), 0o644)
            require(read(path) == previous.raw, "登记期间版本文件已变化，请重新核对。")
            os.replace(temporary, path)
        finally:
            temporary.unlink(missing_ok=True)
    return updated


def verify_archive(archive, expected):
    """Compare the extension payload of a previously authenticated official ZIP, without extraction."""
    prefix = "TwinSync.app/Contents/Resources/Extensions/"
    with zipfile.ZipFile(archive) as package:
        entries = {}
        for info in package.infolist():
            if not info.filename.startswith(prefix):
                continue
            name = info.filename[len(prefix):]
            if name in ("", "chrome/", "zen/") and info.is_dir():
                continue
            require(name not in entries and not stat.S_ISLNK(info.external_attr >> 16)
                    and 0 < info.file_size <= LIMIT, "扩展归档包含重复、链接或无效文件。")
            entries[name] = info
        files = {side + "/" + name for side in SIDES for name in FILES}
        require(set(entries) in (files, files | {LEDGER}), "扩展归档包含缺失或多余的文件。")
        current = snapshot(lambda side, name: package.read(entries[side + "/" + name]))
        if LEDGER in entries:
            prior = Index(package.read(entries[LEDGER])).bind(current)
        else:
            prior = Index(None, legacy=(current["chrome"][0], current))
        expected.extends(prior)
        return prior


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    commands = cli.add_subparsers(dest="action", required=True)
    commands.add_parser("record", help="append the new versions in the current manifests")
    commands.add_parser("check", help="verify sources and optionally a staged Extensions directory").add_argument(
        "--bundle", type=Path)
    commands.add_parser("verify-archive", help="compare a trusted release ZIP to the registry").add_argument(
        "archive", type=Path)
    args = cli.parse_args()
    if args.action == "record":
        index = record(ROOT)
    elif args.action == "verify-archive":
        index = verify_archive(args.archive, Index(read(ROOT / LEDGER)))
    else:
        index = from_source(lambda name: read(ROOT / name))
        if args.bundle:
            check_bundle(args.bundle, index)
    print("已核对扩展版本", "、".join(f"{side} {index.current(side)}" for side in SIDES))


if __name__ == "__main__":
    try:
        main()
    except ExtensionError as error:
        sys.exit(str(error))
    except (OSError, zipfile.BadZipFile, RuntimeError, EOFError):
        sys.exit("无法读取或写入扩展文件。请核对来源及目录。")
