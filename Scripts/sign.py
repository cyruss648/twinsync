#!/usr/bin/env python3
"""Sign the assembled bundle from the inside out. Private material stays off argv."""
import base64
import contextlib
import hashlib
import os
from pathlib import Path
import plistlib
import re
import secrets
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
GUI = "app.twinsync.local.gui"
RELAY = "app.twinsync.local.bridge"
CODESIGN = "/usr/bin/codesign"


def run(args, *, data=None, operation=None):
    env = {k: os.environ[k] for k in ("HOME", "TMPDIR", "USER", "LOGNAME", "LANG", "DEVELOPER_DIR")
           if k in os.environ}
    env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
    task = subprocess.run(args, input=data, capture_output=True, env=env, check=False)
    if task.returncode:
        # Never include private command arguments, password input or a tool's raw output.
        raise RuntimeError(f"{operation or Path(args[0]).name} failed with status {task.returncode}")
    return task.stdout


def keychain(command, *values):
    args = [command, *map(str, values)]
    if any(any(c in part for c in '\r\n\0') for part in args):
        raise ValueError("Invalid Keychain argument")
    text = " ".join('"' + part.replace('\\', '\\\\').replace('"', '\\"') + '"' for part in args)
    if len(text.encode()) > 4000:
        raise ValueError("Keychain command exceeds the safety limit")
    run(["/usr/bin/security", "-q", "-i"], data=(text + "\n").encode(), operation=command)


@contextlib.contextmanager
def signer():
    encoded = os.environ.pop("MACOS_SIGNING_P12_BASE64", "").strip()
    password = os.environ.pop("MACOS_SIGNING_PASSWORD", "")
    if not encoded and not password and not os.environ.get("GITHUB_REF", "").startswith("refs/tags/"):
        yield "-", []
        return
    if not encoded or not password:
        raise RuntimeError("Incomplete release identity. A tag build requires both signing secrets.")
    payload = base64.b64decode(encoded, validate=True)
    expected = (ROOT / "Resources/ReleaseSigner.sha256").read_text().strip()
    if not re.fullmatch("[0-9A-F]{64}", expected):
        raise ValueError("Invalid release fingerprint")
    with tempfile.TemporaryDirectory(prefix="twinsync-sign-") as temp:
        folder = Path(temp)
        bundle = folder / "signer.p12"
        bundle.write_bytes(payload)
        pem = run(["/usr/bin/openssl", "pkcs12", "-in", str(bundle), "-clcerts", "-nokeys",
                   "-passin", "stdin"], data=(password + "\n").encode())
        certificate = run(["/usr/bin/openssl", "x509", "-outform", "der"], data=pem)
        if hashlib.sha256(certificate).hexdigest().upper() != expected:
            raise RuntimeError("The code signing certificate differs from the project's public pin.")
        # macOS uses this certificate selector for codesign and designated requirements.
        identity = hashlib.sha1(certificate).hexdigest().upper()
        session = folder / "release.keychain-db"
        unlock = secrets.token_hex(32)
        keychain("create-keychain", "-p", unlock, session)
        try:
            keychain("unlock-keychain", "-p", unlock, session)
            keychain("import", bundle, "-k", session, "-f", "pkcs12", "-P", password, "-x", "-T", CODESIGN)
            bundle.unlink()
            keychain("set-key-partition-list", "-S", "apple-tool:,apple:", "-s", "-t", "private",
                     "-k", unlock, session)
            yield identity, ["--keychain", str(session)]
        finally:
            keychain("delete-keychain", session)


def sign(app):
    if app.is_symlink() or app.suffix != ".app":
        raise ValueError("Expected an assembled app directory")
    contents = app / "Contents"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    if info.get("CFBundleIdentifier") != GUI:
        raise ValueError("Wrong app ID")
    framework = contents / "Frameworks/Sparkle.framework"
    spark = framework / "Versions/B"
    helpers = [
        spark / "XPCServices/Installer.xpc",
        spark / "XPCServices/Downloader.xpc",
        spark / "Autoupdate",
        spark / "Updater.app",
        framework,
    ]
    relay = contents / "MacOS/TwinBridge"
    main = contents / "MacOS/TwinSync"
    # A project certificate has no Apple Team ID. Restrict the dynamic load to
    # the single embedded framework instead of looking through SwiftPM rpaths.
    framework_id = "Sparkle.framework/Versions/B/Sparkle"
    pinned = "@executable_path/../Frameworks/" + framework_id
    if ("@rpath/" + framework_id).encode() in run(["/usr/bin/otool", "-L", str(main)]):
        run(["/usr/bin/install_name_tool", "-change", "@rpath/" + framework_id, pinned, str(main)])
    imports = run(["/usr/bin/otool", "-L", str(main)]).decode()
    if pinned not in imports or "@rpath/" + framework_id in imports:
        raise ValueError("Unexpected Sparkle load path")
    with signer() as (identity, options):
        for target in [*helpers, relay, app]:
            if not target.exists() or target.is_symlink():
                raise ValueError(f"Missing or unexpected signing target {target.name}")
            args = [CODESIGN, "--force", "--sign", identity, "--timestamp=none", *options]
            if target != framework:
                args += ["--options", "runtime"]
            if target.name == "Downloader.xpc":
                args.append("--preserve-metadata=entitlements")
            if target == relay:
                args += ["--identifier", RELAY]
            if target == app:
                args += ["--entitlements", str(ROOT / "Resources/LocalSigner.entitlements")]
            expected = None
            if identity != "-" and target in (app, relay):
                ident = GUI if target == app else RELAY
                expected = f'identifier "{ident}" and certificate leaf = H"{identity}"'
                args += ["--requirements", "=designated => " + expected]
            run([*args, str(target)], operation="Sign " + target.name)
            if expected:
                run([CODESIGN, "--verify", "--strict", "--test-requirement", "=" + expected, str(target)])
    run([CODESIGN, "--verify", "--deep", "--strict", str(app)])
    print("Verified", "local ad hoc build" if identity == "-" else "release certificate and nested signatures")


if __name__ == "__main__":
    os.umask(0o077)
    if len(sys.argv) != 2:
        raise SystemExit("usage: sign.py </absolute/path/TwinSync.app>")
    sign(Path(sys.argv[1]))
