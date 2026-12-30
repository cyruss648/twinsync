#!/usr/bin/env python3
"""Offline tests. No keychain, app launch, signing tool or network access."""
import base64
import contextlib
import datetime
from dataclasses import replace
import importlib.util
import io
import json
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import urllib.request
import zipfile

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("twinsync_release", Path(__file__).with_name("release.py"))
r = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = r
spec.loader.exec_module(r)

PUB = base64.b64encode(b"x" * 32).decode()
SIG = base64.b64encode(b"y" * 64).decode()
REV = "4" * 40
PREVIOUS_REV = "6" * 40
EXAMPLE = r.Release("1.0.0", 1, datetime.date(2026, 12, 30), ("文案 <A> & B",), PUB, "A" * 64)
CHANGELOG = "## 1.0.0 (1) · 2026-12-30\n\n- 合成样例\n"
INFO = {"CFBundleIdentifier": r.BUNDLE, "CFBundleExecutable": "TwinSync", "CFBundlePackageType": "APPL",
        "LSMinimumSystemVersion": "14.0", "SUFeedURL": r.FEED, "SUPublicEDKey": PUB, "CFBundleVersion": "1",
        "CFBundleShortVersionString": "1.0.0", "SUVerifyUpdateBeforeExtraction": True,
        "SURequireSignedFeed": True, "SURequireFeedBundleIdentifier": True,
        "SUSignedFeedFailureExpirationInterval": 0, "TwinSyncSourceRevision": REV}


def signed(content):
    # A structural fixture, never a valid signature. Production verification is mocked explicitly.
    return content + f"<!-- sparkle-signatures:\nedSignature: {SIG}\nlength: {len(content)}\n-->\n".encode()


def sample_files(release=EXAMPLE):
    archive = b"synthetic-archive"
    items = {release.archive: archive, "appcast.xml": signed(r.feed_xml(release, len(archive), SIG)),
             "RELEASE_NOTES.md": r.release_notes(release, r.digest(archive))}
    items["SHA256SUMS"] = r.checksums(items)
    return items


class MetadataTests(unittest.TestCase):
    def test_current_release_inputs(self):
        info = plistlib.loads((r.ROOT / "Resources/Info.plist").read_bytes())
        release = r.metadata("v" + info["CFBundleShortVersionString"])
        self.assertEqual(release.build, int(info["CFBundleVersion"]))
        for path in ("package.json", "chrome/manifest.json", "zen/manifest.json"):
            self.assertEqual(json.loads((r.ROOT / "Extensions" / path).read_bytes())["version"], release.version)
        self.assertEqual(release.url(release.archive),
                         f"https://github.com/cyruss648/twinsync/releases/download/v{release.version}/TwinSync-{release.version}-macOS.zip")

    def test_tag_and_metadata_fail_closed(self):
        self.assertEqual(r.check_info(INFO, EXAMPLE.tag), ("1.0.0", 1))
        for tag in ("1.0.0", "v1.0", "v1.0.1", "v1.0.0-beta", "v01.0.0", "../v1.0.0"):
            self.assertRaises(r.ReleaseError, r.check_info, INFO, tag)
        for field, bad in (("CFBundleVersion", "01"), ("CFBundleVersion", 1), ("CFBundleVersion", "0"),
                           ("SUFeedURL", "http://invalid.test"), ("CFBundleIdentifier", "other"),
                           ("SURequireSignedFeed", False), ("SUVerifyUpdateBeforeExtraction", 1),
                           ("SURequireFeedBundleIdentifier", False), ("SUPublicEDKey", "invalid"),
                           ("SUEnableSystemProfiling", True), ("LSMinimumSystemVersion", "14.1")):
            self.assertRaises(r.ReleaseError, r.check_info, dict(INFO, **{field: bad}), EXAMPLE.tag)

    def test_signed_feed_failure_interval_is_exact_integer_zero(self):
        missing = INFO.copy()
        del missing["SUSignedFeedFailureExpirationInterval"]
        self.assertRaises(r.ReleaseError, r.check_info, missing, EXAMPLE.tag)
        for bad in (False, True, 0.0, "0", -1, 1, 86400, None):
            changed = dict(INFO, SUSignedFeedFailureExpirationInterval=bad)
            self.assertRaises(r.ReleaseError, r.check_info, changed, EXAMPLE.tag)

    def test_commit_validation_and_annotated_tags(self):
        for good in ("a" * 40, "b" * 64):
            self.assertEqual(r.checked_revision(good), good)
        for bad in ("A" * 40, "e" * 39, "e" * 41, "a" * 63, "g" * 40, "HEAD", None, 1):
            self.assertRaises(r.ReleaseError, r.checked_revision, bad)
        responses = {"/git/ref/tags/v1.0.0": {"ref": "refs/tags/v1.0.0", "object": {"type": "tag", "sha": REV}},
                     "/git/tags/" + REV: {"object": {"type": "commit", "sha": "a" * 64}}}
        self.assertEqual(r.remote_commit(EXAMPLE.tag, responses.get), "a" * 64)

    def test_offline_preflight_does_not_contact_github(self):
        def fake_git(command, *args):
            return b"" if command == "status" else REV.encode()
        with patch.object(r, "git", side_effect=fake_git), patch.object(r.os, "environ", {}), \
                patch.object(r, "fetch") as fetch:
            self.assertEqual(r.source_commit(EXAMPLE.tag), REV)
            fetch.assert_not_called()

    def test_verify_uses_immutable_tag_contents_and_remote_sha_instead_of_head(self):
        data = {"CHANGELOG.md": CHANGELOG.encode(), "Resources/Info.plist": plistlib.dumps(INFO),
                "Resources/ReleaseSigner.sha256": b"A" * 64}
        def fake_git(command, *args):
            if command == "rev-parse":
                self.assertEqual(args[-1], "refs/tags/v1.0.0^{commit}")
                return REV.encode()
            self.assertEqual(command, "show")
            commit, name = args[0].split(":")
            self.assertEqual(commit, REV)
            return data[name]
        tag = {"ref": "refs/tags/v1.0.0", "object": {"type": "commit", "sha": REV}}
        with patch.object(r, "git", side_effect=fake_git), patch.object(r, "fetch", return_value=json.dumps(tag).encode()), \
                patch.object(r, "verify_public") as verify:
            r.verify_tag(EXAMPLE.tag)
            self.assertEqual(verify.call_args.args[1], REV)
            self.assertEqual(verify.call_args.args[0].changes, ("合成样例",))
        with patch.object(r, "tagged_commit", return_value=REV), patch.object(r, "remote_commit", return_value=PREVIOUS_REV), \
                patch.object(r, "verify_public") as verify:
            self.assertRaises(r.ReleaseError, r.verify_tag, EXAMPLE.tag)
            verify.assert_not_called()

    def test_changelog_increasing_without_history_leakage(self):
        new = "## 1.0.1 (2) · 2026-12-31\n\n- New only\n"
        self.assertEqual(r.changelog(new + CHANGELOG, "1.0.1", 2)[1], ("New only",))
        for text in (CHANGELOG, new + CHANGELOG.replace("(1)", "(2)"), new + CHANGELOG.replace("1.0.0", "1.2.0"),
                     new.replace("12-31", "13-35") + CHANGELOG, new.replace("New only", "/Users/test") + CHANGELOG,
                     new.replace("- New only", "# unwanted") + CHANGELOG):
            self.assertRaises(r.ReleaseError, r.changelog, text, "1.0.1", 2)

    def test_signed_feed_binds_every_field(self):
        content = r.feed_xml(EXAMPLE, 3, SIG)
        self.assertIn(b"sparkle:bundleIdentifier", content)
        self.assertIn(b"&lt;A&gt; &amp; B", content)
        with patch.object(r, "verify_signature") as verifier:
            r.verify_feed(EXAMPLE, b"abc", signed(content))
            self.assertEqual([c.args[2] for c in verifier.call_args_list], [content, b"abc"])
            for bad in (content, signed(content) + b"\n", signed(content) + signed(content),
                        signed(content).replace(b"length: ", b"length: 9"),
                        signed(content.replace(b"1.0.0", b"1.1.0")),
                        signed(content.replace(b"app.twinsync.local.gui", b"foreign")),
                        signed(content.replace(b"github.com", b"other.example.test"))):
                self.assertRaises(r.ReleaseError, r.verify_feed, EXAMPLE, b"abc", bad)
            self.assertRaises(r.ReleaseError, r.verify_feed, EXAMPLE, b"bad-size", signed(content))
        with patch.object(r, "verify_signature", side_effect=r.ReleaseError("mock verification failed")):
            self.assertRaises(r.ReleaseError, r.verify_feed, EXAMPLE, b"abc", signed(content))

    def test_no_signing_secret_in_argv_logs_or_environment(self):
        sentinel = base64.b64encode(b"not-a-real-key".ljust(32, b"!")).decode()
        failure = subprocess.CompletedProcess([], 1, stdout=sentinel.encode(), stderr=sentinel.encode())
        with patch.object(r.subprocess, "run", return_value=failure) as call:
            with self.assertRaises(r.ReleaseError) as caught:
                r.sign(Path("/fixture/sign_update"), Path("/fixture/fixture.zip"), sentinel)
            self.assertNotIn(sentinel, str(caught.exception))
            self.assertNotIn(sentinel, repr(call.call_args.args))
            self.assertNotIn("SPARKLE_PRIVATE_KEY", call.call_args.kwargs["env"])
            self.assertEqual(call.call_args.kwargs["input"], (sentinel + "\n").encode())
            self.assertEqual(call.call_args.args[0][1:3], ["--ed-key-file", "-"])

    def test_no_wrong_tool_or_legacy_dsa_fallback(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tool = root / "artifacts/sparkle/Sparkle/bin/sign_update"
            tool.parent.mkdir(parents=True)
            tool.write_bytes(b"mock")
            tool.chmod(0o700)
            self.assertRaises(r.ReleaseError, r.signer_path, root)
            with patch.object(r, "TOOL_HASH", r.digest(b"mock")):
                self.assertEqual(r.signer_path(root), tool.resolve())
                tool.unlink()
                other = tool.parent / "old_dsa_scripts/sign_update"
                other.parent.mkdir()
                other.write_bytes(b"mock")
                other.chmod(0o700)
                self.assertRaises(r.ReleaseError, r.signer_path, root)

    def test_workflow_scopes_secrets_and_launch_check(self):
        ci = (r.ROOT / ".github/workflows/ci.yml").read_text()
        check, rest = ci.split("\n  release:\n")
        publish, rehearsal = rest.split("\n  rehearse:\n")
        self.assertNotIn("secrets.", check)
        self.assertNotIn("environment:", check)
        for scope in (publish, rehearsal):
            self.assertIn("    environment:\n      name: signing\n      deployment: false", scope)
        self.assertIn("workflow_dispatch:", check)
        self.assertIn("github.event_name == 'push'", publish)
        self.assertIn("contents: write", publish)
        self.assertIn("needs: check", publish)
        self.assertIn("github.ref_type == 'tag'", publish)
        self.assertIn("github.repository == 'cyruss648/twinsync'", publish)
        self.assertTrue(all(re.search(r"@[0-9a-f]{40} ", line) for line in ci.splitlines() if "uses: " in line))
        self.assertEqual(ci.count("persist-credentials: false"), ci.count("uses: actions/checkout@"))
        order = [ci.index(text) for text in ("Scripts/check.sh",
                                              "git merge-base --is-ancestor HEAD refs/remotes/origin/main",
                                              "Scripts/build.sh", "Scripts/sign.py", "Scripts/smoke.py",
                                              "release.py prepare", "release.py publish")]
        self.assertEqual(order, sorted(order))
        steps = re.split(r"\n      - (?:name: |&\w+\n        name: )", publish)
        for name, token in (("Scripts/sign.py", "MACOS_SIGNING_P12_BASE64"),
                            ("Scripts/sign.py", "MACOS_SIGNING_PASSWORD"),
                            ("release.py prepare", "SPARKLE_PRIVATE_KEY"), ("release.py publish", "GH_TOKEN")):
            self.assertEqual([name in step for step in steps if token in step], [True])
        stage = next(step for step in steps if "Scripts/build.sh" in step)
        self.assertIn("TWIN_STAGE_ONLY: '1'", stage)
        self.assertIn("UNIVERSAL: '1'", stage)
        self.assertIn("CONFIGURATION: release", stage)
        self.assertIn("TWIN_BUILD_ROOT:", stage)
        launches = [step for step in steps if "Scripts/smoke.py" in step]
        self.assertEqual(len(launches), 2)
        self.assertIn("ditto -x -k", launches[-1])
        self.assertIn('test -n "$MACOS_SIGNING_P12_BASE64"', publish)
        self.assertIn('test -n "$MACOS_SIGNING_PASSWORD"', publish)
        for step in (stage, *launches):
            self.assertNotIn("secrets.", step)
            self.assertNotIn("github.token", step)

    def test_signing_rehearsal_only_runs_for_main_and_cannot_publish(self):
        ci = (r.ROOT / ".github/workflows/ci.yml").read_text()
        release, rehearsal = ci.split("\n  release:\n")[1].split("\n  rehearse:\n")
        for rule in ("github.event_name == 'workflow_dispatch'", "github.ref == 'refs/heads/main'",
                     "github.repository == 'cyruss648/twinsync'", "contents: read", "needs: check",
                     'test "$(git rev-parse HEAD)" = "$GITHUB_SHA"',
                     'test "$(git rev-parse refs/remotes/origin/main)" = "$GITHUB_SHA"'):
            self.assertIn(rule, rehearsal)
        for forbidden in ("publish", "contents: write", "GH_TOKEN", "github.token", "upload-artifact",
                          "git tag ", "git push", "secrets."):
            self.assertNotIn(forbidden, rehearsal)
        aliases = ["full_checkout", "stage", "sign", "launch", "prepare", "verify_packaged"]
        self.assertEqual(re.findall(r"^      - &(\w+)$", release, re.M), aliases)
        self.assertEqual(re.findall(r"^      - \*(\w+)$", rehearsal, re.M), aliases)
        self.assertLess(rehearsal.index('git rev-parse HEAD'), rehearsal.index('- *stage'))


class ArchiveTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.tmp = Path(temporary.name).resolve()
        self.app = self.tmp / r.APP
        contents = self.app / "Contents"
        (contents / "MacOS").mkdir(parents=True)
        (contents / "Info.plist").write_bytes(plistlib.dumps(INFO))
        for name in ("TwinSync", "TwinBridge"):
            (contents / "MacOS" / name).write_bytes(b"synthetic")
            (contents / "MacOS" / name).chmod(0o755)
        manifest = contents / "_CodeSignature/CodeResources"
        manifest.parent.mkdir()
        manifest.write_bytes(b"synthetic")
        manifest.chmod(0o644)
        framework = contents / "Frameworks/Sparkle.framework"
        (framework / "Versions/B/Resources").mkdir(parents=True)
        (framework / "Versions/B/Resources/Info.plist").write_bytes(plistlib.dumps({"CFBundleShortVersionString": r.SPARKLE}))
        (framework / "Versions/B/Sparkle").write_bytes(b"synthetic")
        (framework / "Versions/Current").symlink_to("B")
        (framework / "Resources").symlink_to("Versions/Current/Resources")
        (framework / "Sparkle").symlink_to("Versions/Current/Sparkle")

    def test_real_zip_roundtrip_with_synthetic_app_and_mocked_signatures(self):
        if not Path("/usr/bin/ditto").exists():
            self.skipTest("Requires the macOS archiver")
        out = self.tmp / "output"

        def mock_sign(tool, path, secret):
            if path.suffix == ".xml":
                path.write_bytes(signed(path.read_bytes()))
            else:
                return SIG

        env = {"SPARKLE_PRIVATE_KEY": "synthetic", "TWIN_BUILD_ROOT": str(self.tmp)}
        real_check = r.check_app
        with patch.object(r.os, "environ", env), patch.object(r, "signer_path"), patch.object(r, "check_app") as check, \
                patch.object(r, "commit_of", return_value=REV), \
                patch.object(r, "sign", side_effect=mock_sign), patch.object(r, "verify_signature"):
            with contextlib.redirect_stdout(io.StringIO()):
                r.prepare(self.app, out, EXAMPLE)
            self.assertEqual(check.call_count, 2)
            self.assertEqual([c.args[2] for c in check.call_args_list], [REV, REV])
            self.assertEqual(set(r.verify_files(out, EXAMPLE, REV)), set(EXAMPLE.names))
            with patch.object(r, "check_app", wraps=real_check):
                with self.assertRaisesRegex(r.ReleaseError, "TwinSyncSourceRevision"):
                    r.verify_files(out, EXAMPLE, PREVIOUS_REV)
            env["SPARKLE_PRIVATE_KEY"] = "synthetic"
            self.assertRaises(r.ReleaseError, r.prepare, self.app, out, EXAMPLE)
            (out / EXAMPLE.archive).write_bytes(b"changed")
            self.assertRaises(r.ReleaseError, r.verify_files, out, EXAMPLE, REV)

    def test_reject_owner_only_app_files(self):
        for name, mode in (("MacOS/TwinSync", 0o700), ("MacOS/TwinBridge", 0o700),
                           ("_CodeSignature/CodeResources", 0o600)):
            file = self.app / "Contents" / name
            prior = stat.S_IMODE(file.stat().st_mode)
            file.chmod(mode)
            with self.assertRaisesRegex(r.ReleaseError, "权限"):
                r.check_app(self.app, EXAMPLE, REV)
            file.chmod(prior)

    def test_fail_on_bad_arch_or_wrong_certificate(self):
        with patch.object(r, "run", return_value=b"arm64"):
            self.assertRaises(r.ReleaseError, r.check_app, self.app, EXAMPLE, REV)

        def mock_tools(args, **kwargs):
            if args[0] == "/usr/bin/lipo":
                self.assertEqual(args[1], "-archs")
                return b"x86_64 arm64\n"
            if "--arch" in args:
                self.assertTrue(args[-2].startswith("--extract-certificates="))
                Path(args[-2].split("=", 1)[1] + "0").write_bytes(b"not-the-certificate")
            return b""
        with patch.object(r, "run", side_effect=mock_tools):
            with self.assertRaisesRegex(r.ReleaseError, "签名身份"):
                r.check_app(self.app, EXAMPLE, REV)

    def test_missing_or_mismatched_revision_fails_before_signing(self):
        info = self.app / "Contents/Info.plist"
        with patch.object(r, "run") as tool:
            for revision in (None, "b" * 63, "A" * 40, PREVIOUS_REV):
                fields = INFO.copy()
                if revision is None:
                    del fields["TwinSyncSourceRevision"]
                else:
                    fields["TwinSyncSourceRevision"] = revision
                info.write_bytes(plistlib.dumps(fields))
                self.assertRaises(r.ReleaseError, r.check_app, self.app, EXAMPLE, REV)
            tool.assert_not_called()

    def test_release_rejects_embedded_build_paths_in_both_executables(self):
        with patch.object(r, "run") as tool:
            for name in ("TwinSync", "TwinBridge"):
                binary = self.app / "Contents/MacOS" / name
                for path in (b"/Users/test/project", b"/var/folders/xx/test", b"/private/tmp/test",
                             b"./out/Intermediates.noindex/Release/"):
                    binary.write_bytes(b"synthetic\0" + path + b"\0other")
                    with self.assertRaisesRegex(r.ReleaseError, "构建路径"):
                        r.check_app(self.app, EXAMPLE, REV)
                binary.write_bytes(b"synthetic")
            tool.assert_not_called()

    def test_rejects_private_files_and_external_links(self):
        with patch.object(r, "run") as tool:
            private = self.app / "Contents/example.csv"
            private.write_bytes(b"synthetic")
            self.assertRaises(r.ReleaseError, r.check_app, self.app, EXAMPLE, REV)
            private.unlink()
            private.symlink_to(self.tmp)
            self.assertRaises(r.ReleaseError, r.check_app, self.app, EXAMPLE, REV)
            tool.assert_not_called()

    def test_zip_traversal_and_symlink_escape(self):
        archive = self.tmp / "unsafe.zip"
        for path in ("TwinSync.app/../bad", "Other.app/Contents/Info.plist", "/absolute", "TwinSync.app/file"):
            with zipfile.ZipFile(archive, "w") as stream:
                name = zipfile.ZipInfo(path)
                name.external_attr = (stat.S_IFLNK | 0o777) << 16
                stream.writestr(name, "../../outside")
            self.assertRaises(r.ReleaseError, r.check_archive, archive)


class FakeGitHub:
    """State machine for draft creation, binary uploads and publication."""

    def __init__(self):
        self.release = None
        self.older = []
        self.writes = []
        self.lose_responses = False
        self.deny_list = False
        self.commit = REV
        self.upload_failed = False

    def __call__(self, url, *, token, method="GET", payload=None, **kwargs):
        if method != "GET":
            self.writes.append((method, url))
        if token != "fake-token":
            raise AssertionError("Unexpected token")
        if url.endswith("/git/ref/tags/v1.0.0"):
            result = {"ref": "refs/tags/v1.0.0", "object": {"type": "commit", "sha": self.commit}}
        elif url.endswith("/git/ref/tags/v0.9.0"):
            result = {"ref": "refs/tags/v0.9.0", "object": {"type": "commit", "sha": PREVIOUS_REV}}
        elif url.startswith(r.API + "/releases?"):
            if self.deny_list:
                raise r.RequestError("mock read failed")
            result = self.older + ([self.release] if self.release else [])
        elif url == r.API + "/releases" and method == "POST":
            if self.release:
                raise AssertionError("Duplicate release creation")
            self.release = dict(json.loads(payload), id=17, assets=[])
            result = self.release
        elif url == r.API + "/releases/17" and method == "GET":
            result = self.release
        elif url.startswith(r.UPLOAD + "/releases/17/assets?name=") and method == "POST":
            if self.upload_failed:
                raise r.RequestError("upload status unknown")
            name = url.split("?name=")[1]
            result = {"name": name, "size": len(payload), "digest": "sha256:" + r.digest(payload), "state": "uploaded"}
            self.release["assets"].append(result)
        elif url == r.API + "/releases/17" and method == "PATCH":
            if len(self.release["assets"]) != 4 or not self.release["draft"]:
                raise AssertionError("Unexpected publish")
            self.release.update(json.loads(payload))
            result = self.release
        else:
            raise AssertionError("Unexpected HTTP call")
        if self.lose_responses and method != "GET":
            raise r.RequestError("mock missing response")
        return json.dumps(result).encode()


class PublicationTests(unittest.TestCase):
    def setUp(self):
        self.files = sample_files()
        self.server = FakeGitHub()
        self.publisher = r.Publisher(EXAMPLE, REV, self.files, "fake-token")
        for mock in (patch.object(r, "fetch", side_effect=self.server), patch.object(r.time, "sleep")):
            mock.start()
            self.addCleanup(mock.stop)
        for redirect in (contextlib.redirect_stdout, contextlib.redirect_stderr):
            stream = redirect(io.StringIO())
            stream.__enter__()
            self.addCleanup(stream.__exit__, None, None, None)

    def test_no_duplicate_if_server_accepted_all_writes_but_lost_responses(self):
        self.server.lose_responses = True
        self.publisher.publish()
        self.assertFalse(self.server.release["draft"])
        self.assertEqual(self.server.release["make_latest"], "true")
        self.assertEqual([m for m, _ in self.server.writes], ["POST"] * 5 + ["PATCH"])
        self.publisher.publish()
        self.assertEqual(len(self.server.writes), 6)

    def test_block_failed_lookup_and_moved_tag(self):
        self.server.deny_list = True
        self.assertRaises(r.RequestError, self.publisher.publish)
        self.server.deny_list = False
        self.server.commit = "b" * 40
        self.assertRaises(r.ReleaseError, self.publisher.publish)
        self.assertFalse(self.server.writes)

    def test_never_overwrite_existing_different_release_or_draft(self):
        self.publisher.publish()
        self.server.writes.clear()
        self.server.release["assets"][0]["size"] += 1
        self.assertRaises(r.ReleaseError, self.publisher.publish)
        self.server.release.update(draft=True, body="unrelated")
        self.assertRaises(r.ReleaseError, self.publisher.publish)
        self.assertFalse(self.server.writes)

    def test_reconcile_draft_and_no_blind_retry(self):
        self.server.upload_failed = True
        self.assertRaises(r.ReleaseError, self.publisher.publish)
        self.assertTrue(self.server.release["draft"])
        self.assertEqual(len(self.server.writes), 2)
        self.server.upload_failed = False
        self.publisher.publish()
        self.assertEqual(sum(url == r.API + "/releases" for _, url in self.server.writes), 1)
        self.assertFalse(self.server.release["draft"])

    def test_incomplete_starter_asset_does_not_trigger_patching_or_deletion(self):
        self.server.upload_failed = True
        self.assertRaises(r.ReleaseError, self.publisher.publish)
        self.server.release["assets"].append({"name": EXAMPLE.archive, "state": "starter"})
        self.server.upload_failed = False
        self.assertRaises(r.ReleaseError, self.publisher.publish)
        self.assertEqual(len(self.server.writes), 2)

    def test_cannot_replace_newer_public_build(self):
        self.server.older.append({"name": "双栖 TwinSync 1.1.0 (2)", "tag_name": "v1.1.0",
                                  "draft": False, "prerelease": False})
        self.assertRaises(r.ReleaseError, self.publisher.publish)
        self.assertFalse(self.server.writes)

    def previous(self):
        prior = replace(EXAMPLE, version="0.9.0")
        files = sample_files(prior)
        previous = {"id": 11, "name": prior.title, "tag_name": prior.tag, "draft": False, "prerelease": False,
                    "body": r.release_body(PREVIOUS_REV, files), "assets": [
                        {"name": name, "state": "uploaded", "size": len(data), "digest": "sha256:" + r.digest(data)}
                        for name, data in files.items()]}
        self.server.older.append(previous)
        self.publisher.release = replace(EXAMPLE, build=2)
        self.publisher.files = sample_files(self.publisher.release)
        return prior, files

    def test_reject_key_change_missing_predecessor_and_damaged_download_before_draft(self):
        self.publisher.release = replace(EXAMPLE, build=2)
        self.assertRaises(r.ReleaseError, self.publisher.publish)
        prior, _ = self.previous()
        with patch.object(r, "tagged_commit", return_value=PREVIOUS_REV), patch.object(r, "git"), \
                patch.object(r, "verify_public", side_effect=r.ReleaseError("fixture damaged")) as verify:
            for changed in (replace(prior, public=base64.b64encode(b"b"*32).decode()),
                            replace(prior, fingerprint="B" * 64)):
                with patch.object(r, "metadata", return_value=changed):
                    self.assertRaises(r.ReleaseError, self.publisher.publish)
                verify.assert_not_called()
            with patch.object(r, "metadata", return_value=prior):
                self.assertRaises(r.ReleaseError, self.publisher.publish)
            verify.assert_called_once()
            self.assertFalse(self.server.writes)

    def test_previous_signed_release_verified_before_new_draft(self):
        prior, files = self.previous()
        def network(url, **kwargs):
            if url.startswith(r.WEB + "/"):
                self.assertNotIn("token", kwargs)
                self.assertFalse(self.server.writes)
                return files[url.split("/")[-1]]
            return self.server(url, **kwargs)
        with patch.object(r, "tagged_commit", return_value=PREVIOUS_REV), patch.object(r, "git"), \
                patch.object(r, "metadata", return_value=prior), patch.object(r, "verify_files") as verify, \
                patch.object(r, "fetch", side_effect=network):
            self.publisher.publish()
            self.assertFalse(self.server.release["draft"])
            self.assertEqual(verify.call_args.args[1:], (prior, PREVIOUS_REV))
            self.assertTrue(verify.call_args.kwargs["previous"])

    def test_public_latest_can_lag_and_download_retries_are_read_only(self):
        requests = []

        def anonymous(url, *, limit):
            requests.append(url)
            if len(requests) == 1:
                return b"old cached appcast"
            return self.files[url.split("/")[-1]]
        with patch.object(r, "fetch", side_effect=anonymous):
            r.verify_public(EXAMPLE, REV, self.files)
        self.assertEqual(requests.count(r.FEED), 2)
        self.assertTrue(set(EXAMPLE.url(n) for n in EXAMPLE.names) <= set(requests))
        with patch.object(r, "fetch", return_value=b"wrong"):
            self.assertRaises(r.RequestError, r.verify_public, EXAMPLE, REV, self.files)
        self.assertFalse(self.server.writes)

    def test_token_cannot_follow_a_redirect(self):
        req = urllib.request.Request(r.API + "/releases", headers={"Authorization": "Bearer synthetic"})
        self.assertRaises(r.ReleaseError, r.Redirects().redirect_request, req, None, 302, "", {}, r.FEED)
        req = urllib.request.Request(r.FEED)
        for dest in ("http://github.com/download", "https://bad.invalid/", "https://github.com.bad.invalid/"):
            self.assertRaises(r.ReleaseError, r.Redirects().redirect_request, req, None, 302, "", {}, dest)


if __name__ == "__main__":
    unittest.main(verbosity=2)
