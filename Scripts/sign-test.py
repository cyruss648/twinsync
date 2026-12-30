#!/usr/bin/env python3
"""Offline checks for signing orchestration. No real keychain, identity or tools."""
import base64
import contextlib
import hashlib
import importlib.util
import io
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import call, patch

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("twinsync_sign", Path(__file__).with_name("sign.py"))
sign = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sign)


class SigningTests(unittest.TestCase):
    def setUp(self):
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        self.folder = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="sign test "))).resolve()
        self.session = self.folder / "session.keychain-db"
        self.env = {"GITHUB_ACTIONS": "true", "RUNNER_TEMP": str(self.folder)}
        stack.enter_context(patch.object(sign.os, "environ", self.env))
        # Fail closed if a new call path ever bypasses the mocked subprocess.run.
        stack.enter_context(patch.object(subprocess, "Popen", side_effect=AssertionError("No processes allowed")))
        self.tool = stack.enter_context(patch.object(subprocess, "run"))
        self.tool.return_value = subprocess.CompletedProcess([], 0, b"", b"")

    def test_quoted_absolute_paths_round_trip(self):
        first = str(self.folder / 'Team "One".keychain-db')
        second = str(self.folder / "中文 Profile.keychain-db")
        escaped = first.replace('"', '\\"')
        self.tool.return_value.stdout = f'    "{escaped}"\n    "{second}"\n'.encode()
        self.assertEqual(sign.user_keychains(), [first, second])
        self.assertEqual(self.tool.call_args.args[0], [sign.SECURITY, "list-keychains", "-d", "user"])
        for bad in (b'"relative.keychain-db"', b'"/tmp/a\nb"', b'"/tmp/a\x00b"'):
            self.tool.return_value.stdout = bad
            with self.assertRaises((RuntimeError, ValueError)):
                sign.user_keychains()

    def test_keychain_secrets_travel_only_on_stdin(self):
        marker = 'fictional "input" \\ value'
        for name in ("MACOS_SIGNING_PASSWORD", "MACOS_SIGNING_P12_BASE64", "SPARKLE_PRIVATE_KEY", "GH_TOKEN"):
            self.env[name] = marker
        sign.keychain("unlock-keychain", "-p", marker, self.session)
        args, kwargs = self.tool.call_args
        self.assertEqual(args[0], [sign.SECURITY, "-q", "-i"])
        self.assertFalse(set(kwargs["env"]).intersection(self.env))
        self.assertTrue(kwargs["capture_output"])
        text = kwargs["input"].decode()
        self.assertEqual(text.count("\n"), 1)
        self.assertEqual(shlex.split(text), ["unlock-keychain", "-p", marker, str(self.session)])
        for unsafe in ("a\nb", "a\rb", "a\0b", "字" * 1500):
            with self.assertRaises(ValueError):
                sign.keychain("unlock-keychain", "-p", unsafe, self.session)
        self.tool.assert_called_once()

    def test_failures_expose_only_stage_status_and_static_category(self):
        for hint, category in (
            ("No identity found", "identity-unavailable"),
            ("errSecInternalComponent", "security-internal"),
            ("User interaction is not allowed", "interaction-denied"),
            ("unable to build chain", "chain-unavailable"),
            ("unknown diagnostic", "unclassified"),
        ):
            with self.subTest(category=category):
                self.tool.return_value = subprocess.CompletedProcess(
                    [], 1, b"private output", (hint + " /private/synthetic\nprivate message").encode())
                log = io.StringIO()
                with contextlib.redirect_stdout(log), contextlib.redirect_stderr(log), self.assertRaises(RuntimeError) as error:
                    sign.run([sign.CODESIGN, "private argument"], data=b"private input", operation="Sign identity probe")
                self.assertEqual(str(error.exception), f"Sign identity probe failed with status 1 ({category})")
                self.assertEqual(log.getvalue(), "")

    def test_only_tools_producing_distributable_files_use_the_public_creation_mask(self):
        for tool, mask in ((sign.CODESIGN, 0o022), ("/usr/bin/install_name_tool", 0o022),
                           (sign.SECURITY, 0o077), ("/usr/bin/openssl", 0o077)):
            with self.subTest(tool=tool):
                sign.run([tool, "mock"])
                self.assertEqual(self.tool.call_args.kwargs["umask"], mask)

    def test_local_build_never_edits_search_list(self):
        for value in (None, "false"):
            self.env.pop("GITHUB_ACTIONS", None)
            if value:
                self.env["GITHUB_ACTIONS"] = value
            with sign.searchable(self.session):
                pass
        self.tool.assert_not_called()

    def test_runner_removes_only_its_entry_even_if_body_raises(self):
        session = str(self.session)
        old, kept, new = (str(self.folder / name) for name in ("old", "kept", "new entry"))
        before = [old, session, kept]
        during = [session, old, kept]
        after = [new, session, kept]
        with patch.object(sign, "user_keychains", side_effect=[before, during, after]), \
                patch.object(sign, "keychain") as edit:
            with self.assertRaisesRegex(RuntimeError, "synthetic failure"):
                with sign.searchable(self.session):
                    raise RuntimeError("synthetic failure")
        self.assertEqual(edit.call_args_list, [
            call("list-keychains", "-d", "user", "-s", self.session, old, kept),
            call("list-keychains", "-d", "user", "-s", new, kept),
        ])

    def test_runner_leaves_concurrently_removed_session_alone(self):
        old, new = str(self.folder / "old"), str(self.folder / "new")
        reads = [[old], [str(self.session), old], [new]]
        with patch.object(sign, "user_keychains", side_effect=reads), patch.object(sign, "keychain") as edit:
            with sign.searchable(self.session):
                pass
        edit.assert_called_once_with("list-keychains", "-d", "user", "-s", self.session, old)

    def test_runner_rejects_unsuccessful_prepend_and_cleans_up(self):
        # The simulated command returned success but the session is not first.
        another = str(self.folder / "another")
        current = [another, str(self.session)]
        with patch.object(sign, "user_keychains", side_effect=[[], current, current]), \
                patch.object(sign, "keychain") as edit, self.assertRaisesRegex(RuntimeError, "not searchable"):
            with sign.searchable(self.session):
                self.fail("An unverifiable search list must block signing")
        self.assertEqual(edit.call_args_list, [
            call("list-keychains", "-d", "user", "-s", self.session),
            call("list-keychains", "-d", "user", "-s", another),
        ])

    def test_probe_signs_only_copy_and_verifies_requirement_before_cleanup(self):
        identity = "A" * 40
        requirement = f'identifier "{sign.GUI}" and certificate leaf = H"{identity}"'
        probe = self.folder / "signing-probe"

        def copy(source, target):
            self.assertEqual(source, "/usr/bin/true")
            self.assertEqual(target, probe)
            target.write_bytes(b"synthetic probe")

        def command(args, **kwargs):
            self.assertEqual(Path(args[-1]), probe)
            self.assertEqual(probe.stat().st_mode & 0o777, 0o700)
            if "--verify" in args and reject:
                raise RuntimeError("verification rejected")

        for reject in (False, True):
            outcome = self.assertRaisesRegex(RuntimeError, "verification rejected") if reject else contextlib.nullcontext()
            with patch.object(sign.shutil, "copyfile", side_effect=copy), \
                    patch.object(sign, "run", side_effect=command) as run, outcome:
                sign.signing_probe(self.folder, self.session, identity)
            self.assertFalse(probe.exists())
            self.assertEqual(run.call_count, 2)
            signed, verified = [item.args[0] for item in run.call_args_list]
            self.assertEqual(signed[:2], [sign.CODESIGN, "--force"])
            for flag, value in (("--sign", identity), ("--keychain", str(self.session)), ("--options", "runtime"),
                                ("--identifier", sign.GUI), ("--requirements", "=designated => " + requirement)):
                self.assertEqual(signed[signed.index(flag) + 1], value)
            self.assertIn("--timestamp=none", signed)
            self.assertEqual(verified, [sign.CODESIGN, "--verify", "--strict", "--all-architectures",
                                        "--test-requirement", "=" + requirement, str(probe)])

    def test_imported_certificate_and_probe_failures_block_signing_and_delete_session(self):
        certificate = b"synthetic public bytes"
        (self.folder / "Resources").mkdir()
        pin = self.folder / "Resources/ReleaseSigner.sha256"
        pin.write_text(hashlib.sha256(certificate).hexdigest().upper())
        for mismatch in (True, False):
            self.env.update(MACOS_SIGNING_P12_BASE64=base64.b64encode(b"not a key").decode(),
                            MACOS_SIGNING_PASSWORD="synthetic")
            responses = [b"fixture", certificate, b"-----BEGIN CERTIFICATE-----", b"other" if mismatch else certificate]
            with patch.object(sign, "ROOT", self.folder), patch.object(sign, "run", side_effect=responses), \
                    patch.object(sign, "keychain") as edit, \
                    patch.object(sign, "searchable", return_value=contextlib.nullcontext()), \
                    patch.object(sign, "signing_probe", side_effect=RuntimeError("probe failed")) as probe:
                with self.assertRaisesRegex(RuntimeError, "does not match" if mismatch else "probe failed"):
                    with sign.signer():
                        self.fail("A failed check must not release a signing identity")
            self.assertEqual(probe.call_count, 0 if mismatch else 1)
            session = edit.call_args_list[0].args[-1]
            self.assertEqual(edit.call_args, call("delete-keychain", session))
            self.assertEqual(session.parent.parent, self.folder)
            self.assertFalse(session.parent.exists())


if __name__ == "__main__":
    unittest.main()
