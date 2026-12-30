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
import shlex
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
GUI = "app.twinsync.local.gui"
RELAY = "app.twinsync.local.bridge"
CODESIGN = "/usr/bin/codesign"
SECURITY = "/usr/bin/security"


def error_category(stderr):
    # Only emit known, fixed categories. Neither tool output nor argv is public.
    error = stderr.lower()
    for hint, category in (
        (b"no identity found", "identity-unavailable"),
        (b"item could not be found", "identity-unavailable"),
        (b"errsecinternalcomponent", "security-internal"),
        (b"user interaction is not allowed", "interaction-denied"),
        (b"unable to build chain", "chain-unavailable"),
        (b"resource fork", "bundle-attributes"),
        (b"permission denied", "filesystem-permission"),
        (b"read-only file system", "read-only-filesystem"),
        (b"malformed", "malformed-input"),
    ):
        if hint in error:
            return category
    return "unclassified"


def run(args, *, data=None, operation=None):
    env = {k: os.environ[k] for k in ("HOME", "TMPDIR", "USER", "LOGNAME", "LANG", "DEVELOPER_DIR")
           if k in os.environ}
    env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
    # Tool-generated app files must remain readable by users of /Applications.
    # The parent process, imported material and keychain helpers stay private.
    mask = 0o022 if args[0] in (CODESIGN, "/usr/bin/install_name_tool") else 0o077
    task = subprocess.run(args, input=data, capture_output=True, env=env, check=False, umask=mask)
    if task.returncode:
        # Never include private command arguments, password input or a tool's raw output.
        raise RuntimeError(f"{operation or Path(args[0]).name} failed with status {task.returncode}"
                           f" ({error_category(task.stderr)})")
    return task.stdout


def keychain(command, *values):
    args = [command, *map(str, values)]
    if any(any(c in part for c in '\r\n\0') for part in args):
        raise ValueError("Invalid Keychain argument")
    text = " ".join('"' + part.replace('\\', '\\\\').replace('"', '\\"') + '"' for part in args)
    if len(text.encode()) > 4000:
        raise ValueError("Keychain command exceeds the safety limit")
    return run([SECURITY, "-q", "-i"], data=(text + "\n").encode(), operation=command)


def user_keychains():
    paths = shlex.split(run([SECURITY, "list-keychains", "-d", "user"]).decode())
    if any(not Path(path).is_absolute() or any(c in path for c in "\r\n\0") for path in paths):
        raise RuntimeError("Unexpected signing keychain search list")
    return paths


@contextlib.contextmanager
def searchable(session):
    # On a hosted runner --keychain can select the identity without making
    # the certificate visible to the chain lookup. Never change local settings.
    if os.environ.get("GITHUB_ACTIONS") != "true":
        yield
        return
    target = session.resolve()

    def remaining(paths):
        return [path for path in paths if Path(path).resolve() != target]

    try:
        keychain("list-keychains", "-d", "user", "-s", target, *remaining(user_keychains()))
        current = user_keychains()
        if not current or Path(current[0]).resolve() != target:
            raise RuntimeError("Temporary signing keychain is not searchable")
        yield
    finally:
        # Read again to preserve unrelated additions or removals made during signing.
        current = user_keychains()
        keep = remaining(current)
        if len(keep) != len(current):
            keychain("list-keychains", "-d", "user", "-s", *keep)


def signing_probe(folder, session, identity):
    probe = folder / "signing-probe"
    requirement = f'identifier "{GUI}" and certificate leaf = H"{identity}"'
    shutil.copyfile("/usr/bin/true", probe)
    try:
        probe.chmod(0o700)
        run([CODESIGN, "--force", "--sign", identity, "--keychain", str(session),
             "--timestamp=none", "--options", "runtime", "--identifier", GUI,
             "--requirements", "=designated => " + requirement, str(probe)],
            operation="Sign identity probe")
        run([CODESIGN, "--verify", "--strict", "--all-architectures", "--test-requirement",
             "=" + requirement, str(probe)], operation="Verify identity probe")
    finally:
        probe.unlink(missing_ok=True)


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
    runner = os.environ.get("RUNNER_TEMP") if os.environ.get("GITHUB_ACTIONS") == "true" else None
    with tempfile.TemporaryDirectory(prefix="twinsync-sign-", dir=runner) as temp:
        folder = Path(temp).resolve(strict=True)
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
            keychain("set-keychain-settings", "-lut", "3600", session)
            keychain("unlock-keychain", "-p", unlock, session)
            keychain("import", bundle, "-k", session, "-f", "pkcs12", "-P", password, "-x", "-T", CODESIGN)
            bundle.unlink()
            keychain("set-key-partition-list", "-S", "apple-tool:,apple:", "-s", "-t", "private",
                     "-k", unlock, session)
            with searchable(session):
                imported = run([SECURITY, "find-certificate", "-a", "-p", str(session)],
                               operation="Read imported certificate")
                if imported.count(b"-----BEGIN CERTIFICATE-----") != 1:
                    raise RuntimeError("Expected a single project signing certificate")
                der = run(["/usr/bin/openssl", "x509", "-outform", "der"], data=imported)
                if der != certificate:
                    raise RuntimeError("Imported certificate does not match the project certificate")
                signing_probe(folder, session, identity)
                print("Verified imported certificate and signing probe", flush=True)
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
