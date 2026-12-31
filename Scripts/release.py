#!/usr/bin/env python3
"""Build and verify one signed TwinSync release. Only 'publish' writes to GitHub."""
from __future__ import annotations

import argparse
import base64
import datetime as dt
from dataclasses import dataclass
from email.utils import format_datetime
import hashlib
import http.client
import importlib.util
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import stat
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
import zipfile

ROOT = Path(__file__).resolve().parent.parent
# The release commands run with Python -I. Load this adjacent module explicitly
# so the caller's working directory never participates in import resolution.
spec = importlib.util.spec_from_file_location("extension_versions", ROOT / "Scripts/extension_versions.py")
extensions = importlib.util.module_from_spec(spec)
spec.loader.exec_module(extensions)
spec = importlib.util.spec_from_file_location("zen_package", ROOT / "Scripts/zen_package.py")
zen = importlib.util.module_from_spec(spec)
spec.loader.exec_module(zen)

REPO = "cyruss648/twinsync"
WEB = f"https://github.com/{REPO}/releases"
API = f"https://api.github.com/repos/{REPO}"
UPLOAD = f"https://uploads.github.com/repos/{REPO}"
FEED = f"{WEB}/latest/download/appcast.xml"
APP = "TwinSync.app"
BUNDLE = "app.twinsync.local.gui"
SPARKLE = "2.11.1"
# sign_update from Sparkle's SPM artifact, not its legacy DSA script.
TOOL_HASH = "43c249771bafc3aa581228abae00731a012d324691b8292860896635050be76b"
NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", NS)
VERSION = r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)"
HEADER = re.compile(rf"## ({VERSION}) \(([1-9][0-9]*)\) · ([0-9]{{4}}-[0-9]{{2}}-[0-9]{{2}})")
SIGNATURE = re.compile(rb"<!-- sparkle-signatures:\nedSignature: ([A-Za-z0-9+/]{86}==)\nlength: ([0-9]+)\n-->\n\Z")
MIB = 1024 * 1024
TYPES = {"appcast.xml": "application/xml", "RELEASE_NOTES.md": "text/markdown", "SHA256SUMS": "text/plain"}


class ReleaseError(Exception):
    """Only static messages and non-sensitive identifiers are safe to print."""


def require(ok, message):
    if not ok:
        raise ReleaseError(message)


def check_extensions(operation, *args, **kwargs):
    try:
        return operation(*args, **kwargs)
    except (extensions.ExtensionError, zen.ext.ExtensionError, zen.PackageError) as error:
        raise ReleaseError(str(error)) from None


def digest(data):
    return hashlib.sha256(data).hexdigest()


def decode(value, sizes):
    try:
        data = base64.b64decode(value, validate=True)
    except (ValueError, TypeError):
        raise ReleaseError("签名材料编码无效。") from None
    require(len(data) in sizes and base64.b64encode(data).decode() == value, "签名材料长度或格式无效。")
    return data


def read(path, limit=MIB):
    require(not path.is_symlink() and path.is_file() and 0 < path.stat().st_size <= limit,
            "缺少所需文件、文件类型不符或超出大小限制。")
    return path.read_bytes()


def version_tuple(version):
    require(isinstance(version, str) and re.fullmatch(VERSION, version), "版本号必须为 X.Y.Z，不能带前导零。")
    return tuple(map(int, version.split(".")))


@dataclass(frozen=True)
class Release:
    version: str
    build: int
    date: dt.date
    changes: tuple[str, ...]
    public: str
    fingerprint: str
    extensions: extensions.Index
    previous: tuple[str, int] | None = None

    @property
    def tag(self):
        return "v" + self.version

    @property
    def title(self):
        return f"双栖 TwinSync {self.version} ({self.build})"

    @property
    def archive(self):
        return f"TwinSync-{self.version}-macOS.zip"

    @property
    def xpi(self):
        # Releases through 1.1.1 shipped four assets. Their historical file
        # sets must remain verifiable even after the first signed Zen package.
        if version_tuple(self.version) < (1, 2, 0):
            return None
        return zen.name(self.extensions.current("zen"))

    @property
    def names(self):
        return (self.archive, *TYPES) + ((self.xpi, zen.FEED_NAME) if self.xpi else ())

    def url(self, name):
        return f"{WEB}/download/{self.tag}/{name}"


def check_info(info, tag):
    version = info.get("CFBundleShortVersionString")
    version_tuple(version)
    require(tag == "v" + version, "标签必须与 Info.plist 所列版本完全一致。")
    build = info.get("CFBundleVersion")
    require(isinstance(build, str) and re.fullmatch("[1-9][0-9]*", build), "构建号必须为正整数。")
    expected = {"CFBundleIdentifier": BUNDLE, "CFBundleExecutable": "TwinSync", "CFBundlePackageType": "APPL",
                "LSMinimumSystemVersion": "14.0", "SUFeedURL": FEED}
    require(all(info.get(k) == v for k, v in expected.items()), "包标识、最低系统或更新目录与发行配置不符。")
    require(all(info.get(k) is True for k in ("SURequireSignedFeed", "SUVerifyUpdateBeforeExtraction",
                                              "SURequireFeedBundleIdentifier")), "未启用 Sparkle 完整验签。")
    interval = info.get("SUSignedFeedFailureExpirationInterval")
    require(type(interval) is int and interval == 0, "SUSignedFeedFailureExpirationInterval 必须为整数 0。")
    require(info.get("SUEnableSystemProfiling", False) is False, "发布版不能默认发送系统概况。")
    decode(info.get("SUPublicEDKey"), (32,))
    return version, int(build)


def changelog(text, version, build):
    sections = []
    for line in text.splitlines():
        if line.startswith("## "):
            m = HEADER.fullmatch(line)
            require(m, "CHANGELOG.md 的版本标题有误。")
            try:
                date = dt.date.fromisoformat(m[3])
            except ValueError:
                raise ReleaseError("CHANGELOG.md 日期无效。") from None
            sections.append((m[1], int(m[2]), date, []))
        elif sections and line.strip():
            require(line.startswith("- ") and line[2:].strip(), "每条发行说明须为单行 Markdown 列表项。")
            sections[-1][3].append(line[2:].strip())
    require(sections and sections[0][:2] == (version, build), "最新更新记录与待发布版本、构建号不一致。")
    require(sections[-1][1] == 1 and all(s[3] for s in sections), "首个构建号应为 1，各版须有更新记录。")
    for new, old in zip(sections, sections[1:]):
        require(version_tuple(new[0]) > version_tuple(old[0]) and new[1] > old[1],
                "版本和构建号均须递增，最新版本排在前面。")
    changes = tuple(sections[0][3])
    public = "\n".join(changes)
    require(len(public.encode()) <= 24000 and not re.search(
        r"/Users/|/private/|/var/folders/|file://|-----BEGIN |github_pat_|gh[pousr]_[A-Za-z0-9]{20,}"
        r"|(?:SPARKLE_PRIVATE_KEY|MACOS_SIGNING_\w+|AMO_JWT_\w+)\s*=|<!--|[\x00-\x08\x0b-\x1f]", public, re.I),
        "发行说明过长，或可能包含本机路径、凭据、隐藏内容。请人工检查。")
    return sections[0][2], changes, sections[1][:2] if len(sections) > 1 else None


def metadata(tag, root=ROOT, *, revision=None):
    def source(name):
        if revision is None:
            return read(root / name, extensions.LIMIT if name.startswith("Extensions/") else MIB)
        return git("show", f"{checked_revision(revision)}:{name}")

    info = plistlib.loads(source("Resources/Info.plist"))
    version, build = check_info(info, tag)
    date, changes, previous = changelog(source("CHANGELOG.md").decode(), version, build)
    fingerprint = source("Resources/ReleaseSigner.sha256").decode().strip()
    require(re.fullmatch("[A-F0-9]{64}", fingerprint), "发行证书指纹必须为 64 位大写 SHA-256。")
    # Read historical files from that exact tag's Git tree, not the working tree.
    legacy = version if revision is not None and version in extensions.LEGACY else None
    index = check_extensions(extensions.from_source, lambda name: source("Extensions/" + name), legacy=legacy)
    release = Release(version, build, date, changes, info["SUPublicEDKey"], fingerprint, index, previous)
    if release.xpi:
        check_extensions(zen.validate_manifest, source("Extensions/zen/manifest.json"), index.current("zen"))
    return release


def run(args, *, data=None, cwd=None, message="本地发行工具运行失败。"):
    # Never forward signing or GitHub credentials to another process.
    env = {k: os.environ[k] for k in ("HOME", "PATH", "TMPDIR", "DEVELOPER_DIR", "SDKROOT",
                                      "LANG", "CLANG_MODULE_CACHE_PATH", "SWIFT_MODULECACHE_PATH") if k in os.environ}
    result = subprocess.run(args, input=data, capture_output=True, cwd=cwd, env=env, timeout=180, check=False)
    require(result.returncode == 0, message)
    return result.stdout


def git(*args):
    return run(["/usr/bin/git", "--no-replace-objects", *args], cwd=ROOT,
               message="无法核对本地标签、提交或工作区。请完整检出仓库和正式标签。")


def checked_revision(value):
    require(isinstance(value, str) and re.fullmatch(r"(?:[0-9a-f]{40}|[0-9a-f]{64})", value),
            "源码修订必须为完整的小写 Git 提交编号。")
    return value


def commit_of(ref):
    return checked_revision(git("rev-parse", "--verify", f"{ref}^{{commit}}").decode().strip())


def tagged_commit(tag):
    require(re.fullmatch("v" + VERSION, tag), "标签必须为 vX.Y.Z。")
    return commit_of("refs/tags/" + tag)


def source_commit(tag):
    commit = commit_of("HEAD")
    require(tagged_commit(tag) == commit, "本地标签没有指向当前提交。")
    require(not git("status", "--porcelain", "--untracked-files=normal"), "请使用干净的标签检出目录。")
    if os.environ.get("GITHUB_ACTIONS") == "true":
        require(os.environ.get("GITHUB_REPOSITORY") == REPO and os.environ.get("GITHUB_REF") == f"refs/tags/{tag}"
                and commit_of(checked_revision(os.environ.get("GITHUB_SHA"))) == commit,
                "Actions 仓库、标签或提交与当前发行不符。")
    return commit


def check_predecessor(release, commit, tag, prior_commit):
    git("merge-base", "--is-ancestor", prior_commit, commit)
    prior = metadata(tag, revision=prior_commit)
    require(release.previous == (prior.version, prior.build),
            "CHANGELOG.md 中的上一正式版与对应标签的版本或构建号不一致。")
    require(prior.public == release.public and prior.fingerprint == release.fingerprint,
            "上版 Sparkle 公钥或应用签名证书变化，已阻止可能中断升级的发布。")
    check_extensions(release.extensions.check_successor, prior.extensions)
    return prior


def check_history(release, commit):
    # This offline check uses the previous release section, never a directory
    # supplied by the caller. Publishing still identifies the real GitHub release.
    if release.previous is None:
        require(release.build == 1, "缺少上一正式版本的更新记录。")
        return
    tag = "v" + release.previous[0]
    previous = tagged_commit(tag)
    check_predecessor(release, commit, tag, previous)
    print(f"已离线核对上一正式版 {tag} 的签名身份及扩展记录。")


def check_app(app, release, commit, *, previous=False):
    require(app.name == APP and app.is_dir() and not app.is_symlink(), "必须选择单独的 TwinSync.app。")
    for path in app.rglob("*"):
        if path.is_symlink():
            require(path.resolve(strict=True).is_relative_to(app), "应用包含指向包外的链接。")
        require(not path.name.startswith(".") and path.suffix.lower() not in
                {".p12", ".pfx", ".key", ".pem", ".csv", ".sqlite", ".db", ".sealed", ".log", ".mobileprovision"},
                "应用包含隐藏文件、私有数据或不应发布的证书文件。")
    contents = app / "Contents"
    info = plistlib.loads(read(contents / "Info.plist"))
    require(checked_revision(info.get("TwinSyncSourceRevision")) == checked_revision(commit),
            "应用中的 TwinSyncSourceRevision 与预期的 Git 提交不一致。")
    require(check_info(info, release.tag)[1] == release.build and info["SUPublicEDKey"] == release.public,
            "应用中的构建号或更新公钥不一致。")
    framework = contents / "Frameworks/Sparkle.framework"
    if not previous:
        require(plistlib.loads(read(framework / "Resources/Info.plist"))["CFBundleShortVersionString"] == SPARKLE,
                "应用中的 Sparkle 版本不符。")
    bridge = contents / "MacOS/TwinBridge"
    if not previous:
        for target, permissions in ((contents / "MacOS/TwinSync", 0o755), (bridge, 0o755),
                                    (contents / "_CodeSignature/CodeResources", 0o644)):
            require(target.is_file() and not target.is_symlink()
                    and stat.S_IMODE(target.stat().st_mode) == permissions,
                    "发行包入口或签名文件权限不正确。")
    for executable in (contents / "MacOS/TwinSync", bridge):
        binary_data = read(executable, 180 * MIB)
        require(not any(marker in binary_data for marker in
                        (b"/Users/", b"/var/folders/", b"/private/tmp/", b"Intermediates.noindex/")),
                "发布程序中包含构建路径，请先清除调试映射。")
    check_extensions(extensions.check_bundle, contents / "Resources/Extensions", release.extensions)
    xpi = contents / "Resources" / zen.BUNDLED
    if release.xpi:
        check_extensions(zen.verify, read(xpi), release.extensions)
    else:
        require(not xpi.exists() and not xpi.is_symlink(), "旧版应用内出现未登记的 XPI。")
    for binary in (contents / "MacOS/TwinSync", bridge, framework / "Sparkle"):
        arches = run(["/usr/bin/lipo", "-archs", binary], message="无法读取二进制架构。").decode().split()
        require(set(arches) == {"arm64", "x86_64"}, "主程序、桥接程序及 Sparkle 都必须支持两个架构。")
    for target in (app, bridge):
        run(["/usr/bin/codesign", "--verify", "--deep", "--strict", "--all-architectures", target],
            message="应用或桥接程序代码签名无效。")
        for arch in ("arm64", "x86_64"):
            with tempfile.TemporaryDirectory(prefix="twinsync-cert-") as tmp:
                prefix = Path(tmp) / "signer"
                run(["/usr/bin/codesign", "-d", "--arch", arch, f"--extract-certificates={prefix}", target],
                    message="无法核对签名证书。")
                actual = digest(read(Path(tmp) / "signer0")).upper()
                require(actual == release.fingerprint, "发行签名身份不符，拒绝临时签名或更换证书。")


def check_archive(path):
    # Validate names and links before extracting even when a signature is valid.
    with zipfile.ZipFile(path) as archive:
        names = set()
        links = set()
        size = 0
        for entry in archive.infolist():
            name = entry.filename.rstrip("/")
            parts = name.split("/")
            require(parts[0] == APP and all(p not in ("", ".", "..") for p in parts)
                    and "\\" not in name and name.casefold() not in names, "ZIP 包含重复或越界路径。")
            names.add(name.casefold())
            size += entry.file_size
            require(size <= 512 * MIB, "ZIP 展开后超过大小限制。")
            if stat.S_ISLNK(entry.external_attr >> 16):
                target = PurePosixPath(archive.read(entry).decode())
                require(not target.is_absolute() and ".." not in target.parts and target.parts, "ZIP 内链接越界。")
                links.add(name.casefold())
        for name in names:
            require(not any(str(p) in links for p in PurePosixPath(name).parents), "ZIP 向符号链接下写入文件。")
        require({"twinsync.app/contents/info.plist", "twinsync.app/contents/macos/twinsync",
                 "twinsync.app/contents/macos/twinbridge"}.issubset(names), "ZIP 缺少应用入口。")
        require(archive.testzip() is None, "ZIP 内文件的校验值不匹配。")


def signer_path(build_root):
    artifacts = (build_root / "artifacts").resolve(strict=True)
    candidates = [p for p in artifacts.rglob("bin/sign_update") if p.is_file() and not p.is_symlink()
                  and p.resolve().is_relative_to(artifacts) and os.access(p, os.X_OK)
                  and digest(read(p, 50 * MIB)) == TOOL_HASH]
    require(len(candidates) == 1, "未找到唯一且摘要匹配的 Sparkle 2.11.1 sign_update。请核对 TWIN_BUILD_ROOT。")
    return candidates[0]


def sign(tool, path, secret):
    decode(secret, (32, 96))
    with tempfile.TemporaryDirectory(prefix="twinsync-signer-") as tmp:
        # Some versions treat '-' as a real file if a file of that name exists.
        args = [tool, "--ed-key-file", "-", "--disable-signing-warning", "-p", path]
        # Upstream diagnostic output can contain key material. Always capture it.
        output = run(args, data=(secret + "\n").encode(), cwd=tmp, message="Sparkle 签名失败。")
        if path.suffix == ".xml":
            return None
        value = output.decode().strip()
        decode(value, (64,))
        return value


def verify_signature(public, signature, data):
    decode(public, (32,))
    decode(signature, (64,))
    # The app's public key, not sign_update's default login keychain, is authoritative.
    swift = b"""
import Foundation
import CryptoKit
guard CommandLine.arguments.count == 4,
      let pub = Data(base64Encoded: CommandLine.arguments[1]),
      let sig = Data(base64Encoded: CommandLine.arguments[2]),
      let key = try? Curve25519.Signing.PublicKey(rawRepresentation: pub),
      let bytes = try? Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[3]), options: .mappedIfSafe),
      key.isValidSignature(sig, for: bytes) else { exit(1) }
"""
    with tempfile.TemporaryDirectory(prefix="twinsync-verify-") as tmp:
        path = Path(tmp) / "payload"
        path.write_bytes(data)
        run(["/usr/bin/swift", "-", public, signature, path], data=swift, cwd=tmp,
            message="Sparkle 签名与应用中的公钥或文件内容不匹配。")


def feed_xml(release, length, signature):
    decode(signature, (64,))
    rss = ET.Element("rss", version="2.0")
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "双栖 TwinSync"
    ET.SubElement(channel, f"{{{NS}}}bundleIdentifier").text = BUNDLE
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = release.title
    ET.SubElement(item, "link").text = f"{WEB}/tag/{release.tag}"
    day = dt.datetime.combine(release.date, dt.time.min, tzinfo=dt.timezone.utc)
    ET.SubElement(item, "pubDate").text = format_datetime(day, usegmt=True)
    for name, value in (("version", str(release.build)), ("shortVersionString", release.version),
                        ("minimumSystemVersion", "14.0")):
        ET.SubElement(item, f"{{{NS}}}{name}").text = value
    desc = ET.SubElement(item, "description", {f"{{{NS}}}format": "plain-text"})
    desc.text = "\n".join("• " + line for line in release.changes)
    ET.SubElement(item, "enclosure", {"url": release.url(release.archive), "length": str(length),
                                      "type": "application/octet-stream", f"{{{NS}}}edSignature": signature})
    ET.indent(rss, space="  ")
    return ET.tostring(rss, encoding="utf-8", xml_declaration=True) + b"\n"


def verify_feed(release, archive, feed):
    match = SIGNATURE.search(feed)
    require(match and feed.count(b"<!-- sparkle-signatures:") == 1 and int(match[2]) == match.start(),
            "更新目录缺少有效的签名块或长度不对。")
    content = feed[:match.start()]
    verify_signature(release.public, match[1].decode(), content)
    enclosure = ET.fromstring(content).find("./channel/item/enclosure")
    require(enclosure is not None, "更新目录缺少下载文件。")
    signature = enclosure.get(f"{{{NS}}}edSignature")
    require(content == feed_xml(release, len(archive), signature), "更新目录与版本、说明或文件信息不符。")
    verify_signature(release.public, signature, archive)


def release_notes(release, checksum):
    changes = "\n".join("- " + line for line in release.changes)
    zen_note = ""
    if release.xpi:
        zen_note = (f"- Zen 用户可在双栖「浏览器连接」中定位签名扩展，或下载 "
                    f"[{release.xpi}]({release.url(release.xpi)})。在 Zen 的 about:addons 齿轮菜单中从文件安装。"
                    "重启后仍会加载，请保持附加组件自动更新开启。\n")
    return f"""## {release.title}

{changes}

### 下载和安装

- [下载 {release.archive}]({release.url(release.archive)})。同一个安装包适用于 Apple 芯片和 Intel Mac，系统要求 macOS 14 或更高版本。
- 下载后用 shasum -a 256 核对 ZIP。解压后将 TwinSync.app 放入「应用程序」。
- 本版使用项目自签名证书，未经过 Apple 公证。macOS 可能阻止首次打开。请先核对来源与校验值，再按系统提示决定是否允许打开。无需关闭系统安全功能。
{zen_note}- 检查更新时，双栖会向 GitHub 请求带签名的更新目录。下载更新还会请求安装包。请勿在公开问题中附上书签原件、密码 CSV、个人备份或钥匙串内容。

ZIP SHA-256

    {checksum}

发行证书 SHA-256

    {release.fingerprint}
""".encode()


def checksums(files):
    return "".join(f"{digest(files[name])}  {name}\n" for name in sorted(files) if name != "SHA256SUMS").encode()


def files_from(out, release):
    require(not out.is_symlink() and out.is_dir() and {p.name for p in out.iterdir()} == set(release.names),
            "发行目录中有缺失或额外文件。")
    return {name: read(out / name, 256 * MIB if name == release.archive else MIB) for name in release.names}


def verify_files(out, release, commit, *, previous=False):
    files = files_from(out, release)
    archive = files[release.archive]
    require(files["SHA256SUMS"] == checksums(files), "发行文件的 SHA-256 校验失败。")
    if not previous:
        require(files["RELEASE_NOTES.md"] == release_notes(release, digest(archive)), "公开发行说明与当前版本不符。")
    verify_feed(release, archive, files["appcast.xml"])
    path = out / release.archive
    check_archive(path)
    with tempfile.TemporaryDirectory(prefix="twinsync-check-") as tmp:
        run(["/usr/bin/ditto", "-x", "-k", path, tmp], message="无法重新展开安装包。")
        app = Path(tmp).resolve() / APP
        check_app(app, release, commit, previous=previous)
        if release.xpi:
            signed = read(app / "Contents/Resources" / zen.BUNDLED)
            require(signed == files[release.xpi], "公开 XPI 与签名应用内的 Zen 扩展不同。")
            require(files[zen.FEED_NAME] == zen.update_manifest(release.tag, release.extensions.current("zen"), signed),
                    "Zen 更新目录的版本、ID、下载地址、兼容性或 SHA-256 不符。")
    return files


def prepare(app, out, release):
    commit = commit_of("HEAD")
    secret = os.environ.pop("SPARKLE_PRIVATE_KEY", "").strip()
    require(secret, "缺少 SPARKLE_PRIVATE_KEY。")
    build_root = os.environ.get("TWIN_BUILD_ROOT")
    require(build_root, "需要指定 TWIN_BUILD_ROOT。")
    tool = signer_path(Path(build_root))
    require(not app.is_symlink() and not out.is_symlink() and not out.exists(), "输出目录须为未使用的新路径。")
    app = app.resolve(strict=True)
    require(not out.resolve().is_relative_to(app), "发行文件必须保存在应用包外。")
    check_app(app, release, commit)
    out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=out.parent, prefix=".twinsync-stage-") as tmp:
        # Final rename within the same volume. No unsigned artifact can be uploaded by accident.
        stage = Path(tmp).resolve() / "assets"
        stage.mkdir()
        archive = stage / release.archive
        run(["/usr/bin/ditto", "-c", "-k", "--norsrc", "--noextattr", "--keepParent", app, archive],
            message="无法创建 ZIP。")
        data = read(archive, 256 * MIB)
        signature = sign(tool, archive, secret)
        feed = stage / "appcast.xml"
        feed.write_bytes(feed_xml(release, len(data), signature))
        sign(tool, feed, secret)
        (stage / "RELEASE_NOTES.md").write_bytes(release_notes(release, digest(data)))
        if release.xpi:
            signed = read(app / "Contents/Resources" / zen.BUNDLED)
            (stage / release.xpi).write_bytes(signed)
            (stage / zen.FEED_NAME).write_bytes(zen.update_manifest(release.tag, release.extensions.current("zen"), signed))
        (stage / "SHA256SUMS").write_bytes(checksums({p.name: p.read_bytes() for p in stage.iterdir()}))
        verify_files(stage, release, commit)
        require(commit_of("HEAD") == commit, "打包期间源码提交已变化，未输出发行文件。")
        # mkdir is exclusive, including for symlinks or a competing release.
        out.mkdir(mode=0o700)
        for name in release.names:
            (stage / name).rename(out / name)
    print(f"{release.tag} ZIP SHA-256 {digest(data)}")


class RequestError(ReleaseError):
    pass


class Redirects(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        dest = urllib.parse.urlsplit(newurl)
        host = dest.hostname or ""
        require(not req.has_header("Authorization") and req.get_method() == "GET"
                and dest.scheme == "https" and not dest.username and dest.port in (None, 443)
                and (host == "github.com" or host.endswith(".githubusercontent.com")),
                "拒绝向其他地址转发令牌、上传请求或公开下载。")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def fetch(url, *, token=None, method="GET", payload=None, mime=None, limit=16 * MIB):
    headers = {"User-Agent": "TwinSync-release/1", "Cache-Control": "no-cache"}
    if url.startswith(API + "/") or url.startswith(UPLOAD + "/"):
        headers.update({"X-GitHub-Api-Version": "2026-03-10", "Accept": "application/vnd.github+json"})
    if token:
        require(url.startswith((API + "/", UPLOAD + "/")), "目标不是指定的 GitHub API。")
        headers["Authorization"] = "Bearer " + token
    if mime:
        headers["Content-Type"] = mime
    request = urllib.request.Request(url, data=payload, headers=headers, method=method)
    try:
        with urllib.request.build_opener(Redirects()).open(request, timeout=60) as response:
            data = response.read(limit + 1)
            length = response.headers.get("Content-Length")
            if len(data) > limit or (length and str(len(data)) != length):
                raise RequestError("GitHub 返回了不完整或超出大小限制的文件。")
            return data
    except urllib.error.HTTPError as error:
        raise RequestError(f"GitHub {method} 返回 HTTP {error.code}。") from None
    except (OSError, http.client.HTTPException, urllib.error.URLError):
        raise RequestError(f"GitHub {method} 未获得可确认的响应。") from None


def json_response(data):
    try:
        value = json.loads(data)
    except (UnicodeError, ValueError):
        raise RequestError("GitHub 返回了无效的 JSON。") from None
    require(isinstance(value, (dict, list)), "GitHub 响应格式不正确。")
    return value


def retry_read(operation, delays=(0, 2, 5, 10)):
    for delay in delays:
        if delay:
            time.sleep(delay)
        try:
            return operation()
        except RequestError:
            if delay == delays[-1]:
                raise


def release_body(commit, files):
    marker = f"<!-- twinsync:{commit}:{digest(files['SHA256SUMS'])} -->"
    return files["RELEASE_NOTES.md"].decode().rstrip() + "\n\n" + marker


def release_matches(remote, release, commit, files):
    body = remote.get("body") or ""
    return (remote.get("tag_name") == release.tag and remote.get("name") == release.title
            and remote.get("prerelease") is False and isinstance(remote.get("draft"), bool)
            and body.replace("\r\n", "\n").rstrip() == release_body(commit, files))


def checked_assets(remote, files, *, complete):
    assets = remote.get("assets")
    require(isinstance(assets, list), "GitHub 未返回附件列表。")
    seen = set()
    for asset in assets:
        name = asset.get("name")
        require(name in files and name not in seen and asset.get("state") == "uploaded"
                and asset.get("size") == len(files[name]) and asset.get("digest") == "sha256:" + digest(files[name]),
                "附件名称、状态、大小或摘要不一致。已保留现状，请检查原草稿。")
        seen.add(name)
    if complete:
        require(seen == set(files), "远端附件不完整，停止发布。")
    return seen


def remote_commit(tag, get):
    require(re.fullmatch("v" + VERSION, tag), "远端标签格式无效。")
    ref = get(f"/git/ref/tags/{tag}")
    require(ref.get("ref") == f"refs/tags/{tag}", "远端未找到同名标签。")
    obj = ref["object"]
    for _ in range(5):
        if obj.get("type") != "tag":
            break
        obj = get("/git/tags/" + checked_revision(obj.get("sha")))["object"]
    require(obj.get("type") == "commit", "远端标签必须指向一个提交。")
    return checked_revision(obj.get("sha"))


def previous_identity(remote):
    if remote is None:
        return None
    assets = sorted((asset["name"], asset.get("size"), asset.get("digest")) for asset in remote["assets"])
    return remote["id"], remote["tag_name"], remote["name"], remote.get("body"), assets


class Publisher:
    """Write one draft at a time. A lost response causes reads, never a repeated write."""

    def __init__(self, release, commit, files, token):
        require(token, "发布需要 GH_TOKEN。")
        self.release, self.commit, self.files, self.token = release, checked_revision(commit), files, token

    def get(self, route):
        return retry_read(lambda: json_response(fetch(API + route, token=self.token)))

    def write(self, method, route, *, obj=None, asset=None):
        if asset is None:
            url, data, mime = API + route, json.dumps(obj).encode(), "application/json"
        else:
            url = UPLOAD + route + "?" + urllib.parse.urlencode({"name": asset})
            mime = {**TYPES, zen.FEED_NAME: "application/json",
                    self.release.xpi: "application/x-xpinstall"}.get(asset, "application/zip")
            data = self.files[asset]
        try:
            return json_response(fetch(url, token=self.token, method=method, payload=data, mime=mime))
        except RequestError as error:
            print(f"{error} 将按原始标签、发行编号和附件摘要核对，不自动重复写入。", file=sys.stderr)
            return None

    def check_tag(self):
        require(remote_commit(self.release.tag, self.get) == self.commit, "远端标签没有指向已验证的提交。")

    def check_previous(self, previous):
        if previous is None:
            require(self.release.build == 1, "未找到上版正式发行，无法验证升级签名连续性。")
            return None
        tag = previous["tag_name"]
        commit = tagged_commit(tag)
        require(remote_commit(tag, self.get) == commit, "上版远端标签的提交与本地不一致。")
        prior = check_predecessor(self.release, self.commit, tag, commit)
        require(prior.title == previous["name"], "上版发行身份与正式标签不一致。")
        # A repository pin alone does not prove that the actual installed version used it.
        verify_public(prior, commit, previous=previous)
        return commit

    def check_identity(self, remote):
        require(isinstance(remote.get("id"), int) and remote["id"] > 0
                and release_matches(remote, self.release, self.commit, self.files),
                "同名发行已存在但与当前提交或文件不一致，拒绝修改。")

    def existing(self):
        # A failed lookup (including HTTP 404) is never proof that a draft is absent.
        matches = []
        latest = None
        page = 1
        while True:
            rows = self.get(f"/releases?per_page=100&page={page}")
            require(isinstance(rows, list), "无法确认现有发行列表。")
            for row in rows:
                if row.get("tag_name") == self.release.tag:
                    self.check_identity(row)
                    matches.append(row)
                elif row.get("draft") is False and row.get("prerelease") is False:
                    previous = re.fullmatch(rf"双栖 TwinSync ({VERSION}) \(([1-9][0-9]*)\)", row.get("name") or "")
                    require(previous and row.get("tag_name") == "v" + previous[1]
                            and version_tuple(previous[1]) < version_tuple(self.release.version)
                            and int(previous[2]) < self.release.build,
                            "已有正式版的版本或构建号不允许本次发布，或其格式需要人工核对。")
                    if latest is None or version_tuple(previous[1]) > version_tuple(latest["tag_name"][1:]):
                        latest = row
            if len(rows) < 100:
                break
            page += 1
        require(len(matches) <= 1, "存在多个同名草稿，已停止。")
        return (matches[0] if matches else None), latest

    def read_id(self, rid):
        remote = self.get(f"/releases/{rid}")
        self.check_identity(remote)
        require(remote["id"] == rid, "远端发行编号发生变化。")
        return remote

    def publish(self):
        self.check_tag()
        remote, previous = self.existing()
        may_publish = remote is None or remote["draft"]
        if may_publish:
            previous_commit = self.check_previous(previous)
            previous_record = previous_identity(previous)
        if remote is None:
            remote = self.write("POST", "/releases", obj={
                "tag_name": self.release.tag, "name": self.release.title,
                "target_commitish": self.commit, "draft": True, "prerelease": False,
                "body": release_body(self.commit, self.files)})
            if remote is None:
                remote, _ = self.existing()
                require(remote, "新建草稿的结果未确认。请按原始标签核对 GitHub，勿直接重发。")
            self.check_identity(remote)
        rid = remote["id"]
        print(f"GitHub Release #{rid} · {self.release.tag}")
        remote = self.read_id(rid)
        if remote["draft"]:
            require(may_publish, "已公开的发行变为草稿，请先核对原始状态。")
            for name in self.release.names:
                present = checked_assets(remote, self.files, complete=False)
                if name in present:
                    continue
                require(remote["draft"], "草稿状态有变化，已停止上传。")
                self.write("POST", f"/releases/{rid}/assets", asset=name)
                remote = self.read_id(rid)
                require(name in checked_assets(remote, self.files, complete=False),
                        "未能确认附件上传结果。请检查原草稿，未覆盖或删除任何附件。")
            # Detect a moved tag or a newer published build before making this release public.
            self.check_tag()
            same, predecessor = self.existing()
            require(same and same["id"] == rid, "原草稿不再是该标签的唯一发行。")
            require(previous_identity(predecessor) == previous_record and
                    (predecessor is None or remote_commit(predecessor["tag_name"], self.get) == previous_commit),
                    "上传期间上版发行已变化，请重新核验。")
            remote = self.read_id(rid)
            checked_assets(remote, self.files, complete=True)
            if remote["draft"]:
                self.write("PATCH", f"/releases/{rid}", obj={"draft": False, "prerelease": False, "make_latest": "true"})
        remote = self.read_id(rid)
        require(remote["draft"] is False, "原草稿尚未确认公开，请检查同一发行编号。")
        checked_assets(remote, self.files, complete=True)
        self.check_tag()
        print(f"已确认 GitHub Release #{rid} 公开，正在核验 latest 和公网下载。")


def verify_public(release, commit, expected=None, *, previous=None):
    checked_revision(commit)
    delays = (0, 2, 5, 10, 20, 40)
    if expected is not None:
        # Only an already published release gets the propagation window.
        # One shared budget (377 s of sleeps), not one budget per attachment.
        delays += (60, 70, 80, 90)
    attempt = 0

    def read_public(label, url, limit, reference=None):
        try:
            data = fetch(url, limit=limit)
        except RequestError:
            if expected is None:
                raise
            problem = f"{label} 未能完整读取。"
        else:
            if data == reference or (expected is None and reference is None):
                return data
            problem = (f"{label} 与本次发行内容不一致。" if expected is not None else
                       f"{label} 与 latest 更新目录不一致。")
        if expected is not None and attempt < len(delays):
            print(f"{problem} {delays[attempt]} 秒后重试公网读取（第 {attempt + 1}/{len(delays)} 次）。",
                  file=sys.stderr)
        raise RequestError(problem)

    def download():
        nonlocal attempt
        attempt += 1
        files = {}
        # Compare a complete set from one pass. Check the stable, anonymous
        # latest feed first so a stale redirect never triggers a ZIP download.
        feeds = {"appcast.xml": FEED}
        if release.xpi:
            feeds[zen.FEED_NAME] = zen.FEED
        latest = {name: read_public(f"latest/{name}", url, MIB, expected[name] if expected is not None else None)
                  for name, url in feeds.items()}
        for name in (*release.names[1:], release.archive):
            reference = expected[name] if expected is not None else latest.get(name)
            files[name] = read_public(f"指定版本 {name}", release.url(name),
                                      256 * MIB if name == release.archive else MIB, reference)
        return files

    files = retry_read(download, delays)
    if expected is None:
        if previous is not None:
            require(release_matches(previous, release, commit, files), "上版公开记录不对应目标提交。")
            checked_assets(previous, files, complete=True)
        with tempfile.TemporaryDirectory(prefix="twinsync-public-") as tmp:
            for name, data in files.items():
                (Path(tmp) / name).write_bytes(data)
            verify_files(Path(tmp), release, commit, previous=previous is not None)
    if release.xpi:
        print(f"已核验 {release.tag} 的六个公开文件及 Sparkle 和 Zen 两个 latest 更新目录。")
    else:
        print(f"已核验 {release.tag} 的四个公开文件及 latest 更新目录。")
    print(f"{WEB}/tag/{release.tag}")
    return files


def verify_tag(tag):
    # Resolve immutable tagged metadata, not whatever branch the caller has checked out.
    commit = tagged_commit(tag)

    def public_get(route):
        return retry_read(lambda: json_response(fetch(API + route)))

    def latest():
        remote = public_get("/releases/latest")
        require(isinstance(remote, dict) and remote.get("tag_name") == tag
                and remote.get("draft") is False and remote.get("prerelease") is False
                and type(remote.get("id")) is int and remote["id"] > 0,
                "GitHub Latest 未指向指定的正式版本。")
        return remote

    require(remote_commit(tag, public_get) == commit, "本地与 GitHub 的目标标签提交不一致。")
    release = metadata(tag, revision=commit)
    before = latest()
    files = verify_public(release, commit)
    after = latest()
    require(remote_commit(tag, public_get) == commit and tagged_commit(tag) == commit, "下载期间标签已移动。")
    require(before["id"] == after["id"], "下载期间 GitHub Latest 发行编号已变化。")
    for remote in (before, after):
        require(release_matches(remote, release, commit, files), "GitHub Latest 与标签或发行说明不一致。")
        checked_assets(remote, files, complete=True)
    print(f"已确认 GitHub Latest #{after['id']} 与 {tag} 的提交及附件摘要一致。")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    for action in ("check-history", "preflight", "prepare", "publish", "verify"):
        command = commands.add_parser(action)
        command.add_argument("--tag", required=True)
        if action == "prepare":
            command.add_argument("--app", type=Path, required=True)
        if action in ("prepare", "publish"):
            command.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    if args.action == "verify":
        verify_tag(args.tag)
        return
    release = metadata(args.tag)
    if args.action == "prepare":
        prepare(args.app, args.out.absolute(), release)
    elif args.action in ("preflight", "check-history"):
        commit = source_commit(args.tag) if args.action == "preflight" else commit_of("HEAD")
        check_history(release, commit)
        print(release.title, commit if args.action == "preflight" else f"候选工作区基于 {commit}")
    elif args.action == "publish":
        commit = source_commit(args.tag)
        files = verify_files(args.out.absolute(), release, commit)
        require(source_commit(args.tag) == commit, "核验期间提交或标签变化，未发布。")
        Publisher(release, commit, files, os.environ.pop("GH_TOKEN", "")).publish()
        verify_public(release, commit, files)


if __name__ == "__main__":
    try:
        main()
    except ReleaseError as error:
        sys.exit(str(error))
    except Exception as error:
        # Don't echo server payloads, signing errors, or local paths.
        sys.exit(f"发行检查未完成（{type(error).__name__}）。请核对输入、工具和远端状态。")
