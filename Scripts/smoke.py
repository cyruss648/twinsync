#!/usr/bin/env python3
"""Launch the exact signed binary with in-memory data and an isolated home."""
from pathlib import Path
import os
import plistlib
import subprocess
import sys
import tempfile

if len(sys.argv) != 2:
    raise SystemExit("Usage: smoke.py TwinSync.app")
bundle = Path(sys.argv[1]).resolve(strict=True)
contents = bundle / "Contents"
metadata = plistlib.loads((contents / "Info.plist").read_bytes())
if metadata.get("CFBundleIdentifier") != "app.twinsync.local.gui":
    raise SystemExit("Expected TwinSync.app")
expected = f"TWINSYNC_LAUNCH_OK {metadata['CFBundleShortVersionString']} {metadata['CFBundleVersion']}"
subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "--deep", str(bundle)], check=True)
with tempfile.TemporaryDirectory(prefix="twin-launch-") as temp:
    env = {"HOME": temp, "CFFIXED_USER_HOME": temp, "TMPDIR": temp,
           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"}
    child = subprocess.run(
        [str(contents / "MacOS/TwinSync"), "--verify-launch", "-ApplePersistenceIgnoreState", "YES"],
        capture_output=True, text=True, timeout=40, env=env, cwd=temp)
    if child.returncode != 0 or expected not in child.stdout.splitlines():
        print(child.stderr[-3000:], file=sys.stderr)
        raise SystemExit(f"Packaged app failed to start or render. Exit code {child.returncode}")
    if (Path(temp) / "Library/Application Support/TwinSync").exists():
        raise SystemExit("The in-memory launch must not create a live library")
    print(expected)
