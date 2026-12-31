#!/usr/bin/env python3
"""Fetch a TwinSync XPI from AMO v5. Only --allow-submit permits a new unlisted upload.

Uses the same upload, PUT-by-GUID and approval sequence as Mozilla web-ext.
https://mozilla.github.io/addons-server/topics/api/addons.html
https://mozilla.github.io/addons-server/topics/api/auth.html
No repository modules, third-party imports, subprocesses or credential files.
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import hmac
import http.client
import io
import json
import os
from pathlib import Path
import re
import secrets
import sys
import time
import zipfile

ROOT = Path(__file__).resolve().parents[1] / "Extensions"
HOST = "addons.mozilla.org"
ID = "twinsync@local.invalid"
UPLOAD = "/api/v5/addons/upload/"
ADDON = f"/api/v5/addons/addon/{ID}/"
FEED = "https://github.com/cyruss648/twinsync/releases/latest/download/zen-updates.json"
FILES = {"manifest.json", "background.js", "bridge.js", "bookmarks.js", "fill.js",
         "popup.css", "popup.js", "popup.html", "icon16.png", "icon32.png", "icon48.png", "icon128.png"}
MIB = 1024 * 1024
MAX_XPI = 8 * MIB
VALIDATION_TIMEOUT = 300
APPROVAL_TIMEOUT = 900


class AMOError(Exception):
    """Only fixed diagnostics, validated versions and numeric IDs may be logged."""


class Unconfirmed(AMOError):
    """A transport failure or an inconclusive response. Never replay a write."""


def require(ok, message):
    if not ok:
        raise AMOError(message)


def parse(raw):
    def unique(pairs):
        value = dict(pairs)
        require(len(value) == len(pairs), "JSON 中含有重复字段。")
        return value
    try:
        value = json.loads(raw.decode("utf-8"), object_pairs_hook=unique)
    except (ValueError, RecursionError):
        raise Unconfirmed("没有收到可确认的 JSON 内容。") from None
    require(isinstance(value, dict), "预期的 JSON 对象缺失。")
    return value


def read(path, limit=2 * MIB):
    require(not path.is_symlink() and path.is_file() and 0 < path.stat().st_size <= limit,
            "Zen 扩展输入缺失、类型不符或过大。")
    return path.read_bytes()


def source(path):
    """Bind the upload to this checkout. Leave file metadata and ZIP comments behind."""
    manifest = parse(read(ROOT / "zen/manifest.json"))
    version = manifest.get("version")
    require(isinstance(version, str) and re.fullmatch(r"(?:0|[1-9][0-9]{0,4})(?:\.(?:0|[1-9][0-9]{0,4})){2}", version)
            and version != "0.0.0" and max(map(int, version.split("."))) <= 65535, "Zen 扩展版本无效。")
    gecko = manifest["browser_specific_settings"]["gecko"]
    require(manifest.get("manifest_version") == 3 and gecko.get("id") == ID and gecko.get("update_url") == FEED,
            "Zen 扩展清单、标识或更新地址不符。")
    entries = parse(read(ROOT / "versions.json"))["zen"][version]
    require(set(entries) == FILES, "Zen 扩展版本记录不完整。")
    clean = io.BytesIO()
    with zipfile.ZipFile(io.BytesIO(read(path, MAX_XPI))) as archive, zipfile.ZipFile(clean, "w") as output:
        require(sorted(archive.namelist()) == sorted(FILES), "提交包必须只包含已登记的 Zen 扩展文件。")
        for name in sorted(FILES):
            data = read(ROOT / ("zen" if name == "manifest.json" else "shared") / name)
            require(entries[name] == hashlib.sha256(data).hexdigest() and archive.getinfo(name).file_size == len(data)
                    and archive.read(name) == data, "提交包与仓库中的 Zen 扩展或版本记录不符。")
            info = zipfile.ZipInfo(name)
            info.external_attr = 0o100644 << 16
            output.writestr(info, data)
    require(clean.tell() <= MAX_XPI, "提交包过大。")
    return version, clean.getvalue()


def encode(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=")


def token(issuer, secret):
    now = int(time.time())
    payload = {"iss": issuer, "jti": secrets.token_hex(16), "iat": now, "exp": now + 120}
    content = encode(b'{"alg":"HS256","typ":"JWT"}') + b"." + encode(json.dumps(payload).encode())
    return "JWT " + (content + b"." + encode(hmac.digest(secret.encode(), content, "sha256"))).decode("ascii")


def multipart(blob):
    boundary = "TwinSync-" + secrets.token_hex(24)
    prefix = (f'--{boundary}\r\nContent-Disposition: form-data; name="channel"\r\n\r\nunlisted\r\n'
              f'--{boundary}\r\nContent-Disposition: form-data; name="upload"; filename="TwinSync-Zen.zip"\r\n'
              'Content-Type: application/zip\r\n\r\n')
    return prefix.encode() + blob + f"\r\n--{boundary}--\r\n".encode(), f"multipart/form-data; boundary={boundary}"


def number(value):
    return type(value) is int and value > 0


def download_path(file):
    file_id = file.get("id")
    require(number(file_id), "AMO 文件编号无效。")
    url = file.get("url")
    # The unlisted download is authenticated on AMO itself, not a public mirror.
    # Never let a server-provided absolute URL choose the JWT recipient or path.
    path = rf"/(?:[a-zA-Z-]+/)?firefox/downloads/file/{file_id}/[A-Za-z0-9_.+-]+\.xpi"
    require(isinstance(url, str) and re.fullmatch(r"https://addons\.mozilla\.org" + path, url),
            "AMO 的签名文件地址或文件编号不符合预期。")
    return url[len("https://" + HOST):]


class Client:
    def __init__(self, *, allow_submit=False):
        self.issuer = os.environ.pop("AMO_JWT_ISSUER", "").strip()
        self.secret = os.environ.pop("AMO_JWT_SECRET", "").strip()
        self.allow_submit = allow_submit
        require(self.issuer and self.secret, "请在 signing 环境配置 AMO_JWT_ISSUER 和 AMO_JWT_SECRET。")

    def request(self, path, *, method="GET", body=None, mime=None, xpi_size=None, missing=False):
        if method != "GET":
            require(self.allow_submit and (method, path) in (("POST", UPLOAD), ("PUT", ADDON)),
                    "只读模式不会提交签名。")
        delays = (0, 3, 10, 30) if method == "GET" else (0,)
        for delay in delays:
            if delay:
                time.sleep(delay)
            try:
                return self.exchange(path, method, body, mime, xpi_size, missing)
            except (http.client.HTTPException, OSError, Unconfirmed) as error:
                if delay == delays[-1]:
                    if isinstance(error, Unconfirmed):
                        raise
                    raise Unconfirmed(f"AMO {method} 的网络响应未确认。") from None

    def exchange(self, path, method, body, mime, xpi_size, missing):
        # http.client never follows redirects, retries a request or reads .netrc.
        connection = http.client.HTTPSConnection(HOST, timeout=45)
        try:
            headers = {"User-Agent": "TwinSync/1.2 (https://github.com/cyruss648/twinsync)",
                       "Accept": "*/*" if xpi_size else "application/json", "Accept-Language": "en-US",
                       "Authorization": token(self.issuer, self.secret)}
            if mime:
                headers["Content-Type"] = mime
            connection.request(method, path, body=body, headers=headers)
            response = connection.getresponse()
            code = response.status
            if code in (401, 403):
                raise AMOError(f"AMO HTTP {code}。请核对开发者协议、两步验证、环境密钥和扩展作者权限。")
            if code in (408, 429) or code >= 500:
                raise Unconfirmed(f"AMO HTTP {code}，服务未能确认结果。")
            if code not in (200, 201, 202) and not (missing and code == 404):
                raise AMOError(f"AMO {method} HTTP {code}。请在开发者中心核对提交和版本状态。")
            limit = xpi_size or 2 * MIB
            data = response.read(limit + 1)
            length = response.getheader("Content-Length")
            if not 0 < len(data) <= limit or length is not None and str(len(data)) != length:
                raise Unconfirmed("AMO 返回内容为空、不完整或超出长度限制。")
            if xpi_size:
                require(code == 200 and len(data) == xpi_size, "AMO 签名文件长度不符。")
                return data
            obj = parse(data)
            if code == 404:
                # Neither a proxy's error page nor an unrelated API error is
                # sufficient evidence that a write should be attempted.
                require(obj.get("detail") in ("Not found.", "No Addon matches the given query.",
                                              "No Version matches the given query."),
                        "无法确认 AMO 版本查询的结果。")
                return None
            return obj
        finally:
            connection.close()

    def upload(self, blob, version):
        data, mime = multipart(blob)
        try:
            response = self.request(UPLOAD, method="POST", body=data, mime=mime)
        except Unconfirmed as error:
            raise AMOError(f"{error} 未取得上传编号，请先核对 AMO 的上传记录。未重试上传或创建版本。") from None
        uuid = response.get("uuid")
        require(isinstance(uuid, str) and re.fullmatch("[a-f0-9]{32}", uuid) and response.get("channel") == "unlisted",
                "无法核对 AMO 上传编号或非公开渠道。未创建版本。")
        print(f"Zen {version} 已上传到 AMO 非公开渠道，正在等待验证。", flush=True)
        deadline = time.monotonic() + VALIDATION_TIMEOUT
        while True:
            upload = self.request(f"{UPLOAD}{uuid}/")
            require(upload.get("uuid") == uuid and upload.get("channel") == "unlisted"
                    and upload.get("submitted") is False, "AMO 上传编号、渠道或提交状态已变化。")
            if upload.get("processed") is True:
                require(upload.get("valid") is True, "AMO 验证未通过。请在开发者中心核对，未创建版本。")
                require(upload.get("version") == version, "AMO 读取的版本与目标版本不符。")
                return uuid
            require(upload.get("processed") is False, "无法核对 AMO 验证状态。")
            require(time.monotonic() < deadline, "AMO 验证超时，请先核对上传记录。未创建版本。")
            time.sleep(5)

    def lookup(self, version):
        record = self.request(f"{ADDON}versions/{version}/", missing=True)
        if record is not None:
            check_version(record, version)
        return record

    def submit(self, version, uuid):
        body = json.dumps({"version": {"upload": uuid}}).encode()
        try:
            response = self.request(ADDON, method="PUT", body=body, mime="application/json")
        except AMOError as error:
            # A write can succeed even if the server never confirms it to the
            # caller. Reconcile by GUID + version, never PUT a second time.
            print("正在按原扩展编号和版本号复核 AMO 提交结果。", flush=True)
            for delay in (0, 3, 10, 30):
                if delay:
                    time.sleep(delay)
                record = self.lookup(version)
                if record is not None:
                    return record
            raise AMOError(f"{error} 未确认版本已创建，请核对 AMO。未重发提交。") from None
        require(response.get("guid") == ID, "AMO 返回的扩展编号不符。")
        record = response.get("version")
        check_version(record, version)
        return record

    def sign(self, version, blob):
        record = self.lookup(version)
        if record is None:
            require(self.allow_submit, f"AMO 尚无可查的 Zen {version}。只读运行未提交文件，请先申请非公开签名。")
            uuid = self.upload(blob, version)
            # Another runner may have submitted the same version during validation.
            record = self.lookup(version) or self.submit(version, uuid)
        version_id = record["id"]
        print(f"正在核对 AMO 非公开版本 {version}（编号 {version_id}）。", flush=True)
        deadline = time.monotonic() + APPROVAL_TIMEOUT
        notify = time.monotonic() + 90
        path = f"{ADDON}versions/{version_id}/"
        while True:
            record = self.request(path)
            check_version(record, version)
            require(record["id"] == version_id, "AMO 版本编号已变化。")
            file = record.get("file")
            require(isinstance(file, dict), "AMO 版本缺少文件记录。")
            if file.get("status") == "public":
                break
            require(file.get("status") == "unreviewed", "AMO 版本被禁用、拒绝或状态异常。请先在开发者中心核实。")
            require(time.monotonic() < deadline,
                    f"AMO 版本 {version_id} 仍在等待审核。审批后以只读模式重新运行即可领取签名包。")
            if time.monotonic() >= notify:
                print(f"AMO 版本 {version_id} 正在等待审核，只读查询中。", flush=True)
                notify = time.monotonic() + 90
            time.sleep(15)

        size = file.get("size")
        require(number(size) and size <= MAX_XPI, "AMO 的签名包长度无效。")
        path = download_path(file)
        data = self.request(path, xpi_size=size)
        require(file.get("hash") == "sha256:" + hashlib.sha256(data).hexdigest(), "AMO 签名包摘要与下载内容不符。")
        require(zipfile.is_zipfile(io.BytesIO(data)), "AMO 下载不是有效的 XPI 文件。")
        return data


def check_version(record, version):
    # 'public' is file approval status, not the distribution channel.
    require(isinstance(record, dict) and record.get("version") == version and number(record.get("id"))
            and record.get("channel") == "unlisted" and record.get("is_disabled") is False,
            "AMO 版本、作者权限、非公开渠道或启用状态不符。")


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--source", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--allow-submit", action="store_true", help="允许首次上传并提交目标非公开版本")
    args = parser.parse_args()
    require(not args.output.exists() and not args.output.is_symlink() and args.output.parent.is_dir(),
            "请使用已存在的输出目录和新文件名，避免覆盖现有文件。")
    version, blob = source(args.source)
    signed = Client(allow_submit=args.allow_submit).sign(version, blob)
    with args.output.open("xb") as output:
        os.fchmod(output.fileno(), 0o600)
        output.write(signed)
    print(f"已下载 Zen {version} 非公开签名包，长度和 SHA-256 与 AMO 一致。请继续核验扩展载荷。")


if __name__ == "__main__":
    try:
        main()
    except AMOError as error:
        sys.exit(str(error))
    except Exception:
        sys.exit("AMO 签名步骤未完成，请核对本地文件和开发者中心的原始版本记录。")
