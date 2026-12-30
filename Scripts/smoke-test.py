#!/usr/bin/env python3
"""Exercise launch verification with synthetic bundles only. Never launch a tool or GUI."""
import contextlib
import importlib.util
import io
import os
from pathlib import Path
import plistlib
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("twinsync_smoke", Path(__file__).with_name("smoke.py"))
smoke = importlib.util.module_from_spec(spec)
with patch.object(subprocess, "Popen", side_effect=AssertionError("Unexpected process during import")):
    spec.loader.exec_module(smoke)

INFO = {"CFBundleIdentifier": "app.twinsync.local.gui", "CFBundleShortVersionString": "2.7.1",
        "CFBundleVersion": "63", "CFBundleExecutable": "TwinSync"}
SUCCESS = b"TWINSYNC_LAUNCH_OK 2.7.1 63\n"
PRIVATE = "private-synthetic-value"


class SmokeTests(unittest.TestCase):
    def setUp(self):
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="smoke test "))).resolve()
        stack.enter_context(patch.object(tempfile, "tempdir", str(self.root)))
        stack.enter_context(patch.object(os, "environ", {"GH_TOKEN": PRIVATE, "HOME": str(self.root)}))
        stack.enter_context(patch.object(subprocess, "Popen", side_effect=AssertionError("No processes allowed")))
        self.run = stack.enter_context(patch.object(subprocess, "run", side_effect=self.command))
        self.app = self.root / "TwinSync.app"
        self.contents = self.app / "Contents"
        self.binary = self.contents / "MacOS/TwinSync"
        self.binary.parent.mkdir(parents=True)
        self.binary.write_bytes(b"synthetic, non-executable fixture")
        self.binary.chmod(0o600)
        self.plist = self.contents / "Info.plist"
        self.plist.write_bytes(plistlib.dumps(INFO))
        self.calls = []
        self.sign_status = 0
        self.status = 0
        self.output = SUCCESS
        self.timeout = False
        self.library = False
        self.home = None
        self.expected_time = 7

    def command(self, args, **options):
        argv = list(map(str, args))
        noise = PRIVATE.encode()
        if not self.calls:
            self.calls.append("signature")
            self.assertEqual(argv[0], "/usr/bin/codesign")
            self.assertCountEqual(argv[1:-1], ["--verify", "--strict", "--deep", "--all-architectures"])
            self.assertEqual(argv[-1], str(self.app))
            for stream in ("stdin", "stdout", "stderr"):
                self.assertEqual(options[stream], subprocess.DEVNULL)
            if self.sign_status and options.get("check"):
                raise subprocess.CalledProcessError(self.sign_status, argv, output=noise, stderr=noise)
            return subprocess.CompletedProcess(argv, self.sign_status, stdout=noise, stderr=noise)

        self.calls.append("launch")
        self.assertEqual(argv, [str(self.binary), "--verify-launch", "-ApplePersistenceIgnoreState", "YES"])
        self.assertEqual(options["stdin"], subprocess.DEVNULL)
        self.assertEqual(options["stderr"], subprocess.DEVNULL)
        self.assertFalse(options.get("capture_output"))
        output = options["stdout"]
        self.assertTrue(stat.S_ISREG(os.fstat(output.fileno()).st_mode))
        self.assertTrue(output.seekable())
        self.assertEqual(options["timeout"], self.expected_time)
        env = options["env"]
        self.assertNotIn("GH_TOKEN", env)
        self.home = Path(env["HOME"]).resolve(strict=True)
        self.assertEqual(self.home.parent, self.root)
        for value in (env["CFFIXED_USER_HOME"], env["TMPDIR"], options["cwd"]):
            self.assertEqual(Path(value).resolve(), self.home)
        if self.library:
            (self.home / "Library/Application Support/TwinSync").mkdir(parents=True)
        output.write(self.output)
        output.flush()
        if self.timeout:
            raise subprocess.TimeoutExpired(argv, self.expected_time, output=noise, stderr=noise)
        if self.status and options.get("check"):
            raise subprocess.CalledProcessError(self.status, argv, output=noise, stderr=noise)
        return subprocess.CompletedProcess(argv, self.status, stderr=noise)

    def check_launch(self, *, success=False, calls=("signature", "launch")):
        self.calls.clear()
        stdout, stderr = io.StringIO(), io.StringIO()
        reason = ""
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            if success:
                smoke.smoke(self.app, timeout=7)
                self.assertIn(SUCCESS.decode().strip(), stdout.getvalue().splitlines())
            else:
                with self.assertRaises(SystemExit) as failure:
                    smoke.smoke(self.app, timeout=7)
                reason = failure.exception.code
                self.assertIsInstance(reason, str)
                self.assertTrue(reason)
                self.assertNotIn(SUCCESS.decode().strip(), stdout.getvalue().splitlines())
        self.assertEqual(self.calls, list(calls))
        for text in (reason, stdout.getvalue(), stderr.getvalue()):
            self.assertNotIn(PRIVATE, text)
            self.assertNotIn(str(self.root), text)
        self.report = stdout.getvalue()
        if self.home is not None:
            self.assertFalse(self.home.exists())
        return reason

    def test_cli_rejects_missing_target_and_uses_default_deadline(self):
        with self.assertRaisesRegex(SystemExit, "Usage"):
            smoke.main(["smoke.py"])
        self.run.assert_not_called()
        self.expected_time = 40
        with contextlib.redirect_stdout(io.StringIO()) as stdout:
            smoke.main(["smoke.py", str(self.app)])
        self.assertIn(SUCCESS.decode().strip(), stdout.getvalue().splitlines())
        self.assertFalse(self.home.exists())

    def test_success_requires_the_packaged_version_and_an_isolated_home(self):
        self.output = (PRIVATE + "\n").encode() + SUCCESS
        self.check_launch(success=True)

    def test_wrong_bundle_id_stops_before_verification(self):
        self.plist.write_bytes(plistlib.dumps(dict(INFO, CFBundleIdentifier="other.invalid")))
        self.check_launch(calls=())

    def test_rejected_signature_never_launches(self):
        self.sign_status = 1
        self.assertIn("signature verification failed", self.check_launch(calls=("signature",)))

    def test_missing_marker_wrong_build_version_and_substring_are_rejected(self):
        for data in (b"", PRIVATE.encode(), b"TWINSYNC_LAUNCH_OK 2.7.2 63\n",
                     b"TWINSYNC_LAUNCH_OK 2.7.1 64\n", b"prefix " + SUCCESS, SUCCESS.rstrip() + b" extra\n"):
            with self.subTest(data=data):
                self.output = data
                self.check_launch()

    def test_success_marker_does_not_override_a_crash_or_error(self):
        for status in (-6, 2):
            with self.subTest(status=status):
                self.status = status
                self.assertIn(f"Exit code {status}", self.check_launch())

    def test_timeout_with_or_without_success_marker_fails_without_raw_logs(self):
        self.timeout = True
        for marker in (b"", SUCCESS):
            with self.subTest(marker=marker):
                self.output = (b"TWINSYNC_LAUNCH_STAGE entry\nTWINSYNC_LAUNCH_STAGE graphics-available\n"
                               b"TWINSYNC_LAUNCH_STAGE layout " + PRIVATE.encode() + b"\n\xff\n" + marker)
                self.assertRegex(self.check_launch().lower(), r"timed out|timeout")
                self.assertIn("entry, graphics-available", self.report)
                self.assertNotIn("layout", self.report)

    def test_diagnostic_volume_is_bounded(self):
        self.output = b"TWINSYNC_LAUNCH_STAGE validating\n" * 500 + SUCCESS
        self.check_launch(success=True)
        self.assertEqual(self.report.count("validating"), 20)
        self.output = b"x" * 65536 + b"\n" + SUCCESS
        self.check_launch()
        prefix = SUCCESS.rstrip(b"\n")
        self.output = b"\n" * (65536 - len(prefix)) + prefix + b"-extra\n"
        self.assertIn("exceeded", self.check_launch())

    def test_real_library_creation_is_never_accepted(self):
        self.library = True
        for status, timeout in ((0, False), (2, False), (0, True)):
            with self.subTest(status=status, timeout=timeout):
                self.status, self.timeout = status, timeout
                self.assertIn("live library", self.check_launch())


if __name__ == "__main__":
    unittest.main()
