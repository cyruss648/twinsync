#!/usr/bin/env python3
"""Launch the signed binary in an isolated home and verify its actual SwiftUI window."""
from pathlib import Path
import os
import plistlib
import subprocess
import sys
import tempfile

STAGES = frozenset(b"TWINSYNC_LAUNCH_STAGE " + key for key in (
    b"entry", b"graphics-available", b"graphics-unavailable", b"graphics-unknown",
    b"will-finish", b"did-finish", b"appeared", b"validating", b"layout", b"ready",
    b"present-scene", b"host-workspace", b"host-presented",
    b"invalid-model", b"invalid-window", b"missing-framework", b"missing-version"
))


def smoke(bundle: Path, *, timeout=40):
    bundle = bundle.resolve(strict=True)
    contents = bundle / "Contents"
    metadata = plistlib.loads((contents / "Info.plist").read_bytes())
    if metadata.get("CFBundleIdentifier") != "app.twinsync.local.gui":
        raise SystemExit("Expected TwinSync.app")
    expected = f"TWINSYNC_LAUNCH_OK {metadata['CFBundleShortVersionString']} {metadata['CFBundleVersion']}"
    signature = subprocess.run(
        ["/usr/bin/codesign", "--verify", "--strict", "--deep", "--all-architectures", str(bundle)],
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if signature.returncode != 0:
        raise SystemExit("Packaged app signature verification failed")
    with tempfile.TemporaryDirectory(prefix="twin-launch-") as temp:
        env = {"HOME": temp, "CFFIXED_USER_HOME": temp, "TMPDIR": temp,
               "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"}
        # Only wait for the main executable. A helper inheriting a pipe must
        # not hold communicate() open after the verified process has exited.
        with tempfile.TemporaryFile("w+b", dir=temp) as capture:
            try:
                child = subprocess.run(
                    [str(contents / "MacOS/TwinSync"), "--verify-launch", "-ApplePersistenceIgnoreState", "YES"],
                    stdin=subprocess.DEVNULL, stdout=capture, stderr=subprocess.DEVNULL,
                    timeout=timeout, env=env, cwd=temp)
                result = child.returncode
            except subprocess.TimeoutExpired:
                result = None
            capture.seek(0)
            output = capture.read(64 * 1024 + 1)
            lines = output.splitlines()
        # Never log arbitrary output or OS diagnostics from the signed app.
        stages = [line.split()[-1].decode("ascii") for line in lines if line in STAGES]
        print("Launch stages:", ", ".join(stages[:20]) or "none", flush=True)
        if os.path.lexists(Path(temp) / "Library/Application Support/TwinSync"):
            raise SystemExit("The in-memory launch must not create a live library")
        if result is None:
            raise SystemExit("Packaged app launch timed out")
        if len(output) > 64 * 1024:
            raise SystemExit("Launch diagnostics exceeded the limit")
        if result != 0 or expected.encode() not in lines:
            raise SystemExit(f"Packaged app failed to start or render. Exit code {result}")
        print(expected)


def main(argv):
    if len(argv) != 2:
        raise SystemExit("Usage: smoke.py TwinSync.app")
    smoke(Path(argv[1]))


if __name__ == "__main__":
    main(sys.argv)
