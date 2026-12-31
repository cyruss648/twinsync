#!/usr/bin/env python3
"""Offline tests. No keychain, app launch, signing tool or network access."""
import base64
import contextlib
import datetime
from dataclasses import replace
import importlib.util
import io
import json
import os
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
ext = r.extensions


def synthetic_extensions():
    """Different browser versions and one pool of synthetic shared assets."""
    root = r.ROOT / "Extensions"
    source = {"shared/" + name: name.encode() for name in ext.FILES if name != "manifest.json"}
    published = json.loads((root / ext.LEDGER).read_bytes())
    history = {}
    for side, version in (("chrome", "3.1.2"), ("zen", "1.10.0")):
        history[side] = {v: published[side][v] for v in ext.LEGACY}
        name = side + "/manifest.json"
        manifest = json.loads((root / name).read_bytes())
        manifest["version"] = version
        source[name] = json.dumps(manifest).encode()
        history[side][version] = {file: r.digest(source[ext.source_path(side, file)]) for file in ext.FILES}
    source[ext.LEDGER] = json.dumps(history).encode()
    return source


EXTENSIONS = synthetic_extensions()
EXAMPLE = r.Release("1.0.0", 1, datetime.date(2026, 12, 30), ("文案 <A> & B",), PUB, "A" * 64,
                    ext.from_source(EXTENSIONS.__getitem__))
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
    if release.xpi:
        items[release.xpi] = b"synthetic-xpi"
        items[r.zen.FEED_NAME] = r.zen.update_manifest(release.tag, release.extensions.current("zen"), items[release.xpi])
    items["SHA256SUMS"] = r.checksums(items)
    return items


def sample_latest(files):
    return {"id": 42, "tag_name": EXAMPLE.tag, "name": EXAMPLE.title, "draft": False,
            "prerelease": False, "body": r.release_body(REV, files),
            "assets": [{"name": name, "state": "uploaded", "size": len(data), "digest": "sha256:" + r.digest(data)}
                       for name, data in files.items()]}


class MetadataTests(unittest.TestCase):
    def test_current_release_inputs(self):
        info = plistlib.loads((r.ROOT / "Resources/Info.plist").read_bytes())
        release = r.metadata("v" + info["CFBundleShortVersionString"])
        self.assertEqual(release.build, int(info["CFBundleVersion"]))
        for side in ("chrome", "zen"):
            version = json.loads((r.ROOT / "Extensions" / side / "manifest.json").read_bytes())["version"]
            self.assertEqual(version, release.extensions.current(side))
        self.assertEqual(release.url(release.archive),
                         f"https://github.com/cyruss648/twinsync/releases/download/v{release.version}/TwinSync-{release.version}-macOS.zip")

    def test_real_extension_build_installs_one_registry_and_two_browser_directories(self):
        root = r.ROOT / "Extensions"
        index = ext.from_source(lambda name: ext.read(root / name))
        with tempfile.TemporaryDirectory() as temp:
            dest = Path(temp) / "app with spaces/Contents/Resources/Extensions"
            subprocess.run(["/bin/bash", root / "build.sh", dest], check=True, timeout=30,
                           env={"PATH": os.environ["PATH"], "TMPDIR": temp},
                           stdin=subprocess.DEVNULL, capture_output=True)
            ext.check_bundle(dest, index)
            self.assertEqual((dest / ext.LEDGER).read_bytes(), (root / ext.LEDGER).read_bytes())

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

    def test_both_offline_commands_check_the_same_immutable_predecessor(self):
        candidate = replace(EXAMPLE, version="1.1.0", build=2, previous=(EXAMPLE.version, EXAMPLE.build))
        for command in ("preflight", "check-history"):
            with self.subTest(command=command), patch.object(sys, "argv", ["release.py", command, "--tag", candidate.tag]), \
                    patch.object(r, "source_commit", return_value=REV) as source, \
                    patch.object(r, "commit_of", return_value=REV) as head, \
                    patch.object(r, "tagged_commit", return_value=PREVIOUS_REV) as tag, \
                    patch.object(r, "git") as git, patch.object(r, "fetch") as fetch, \
                    patch.object(r, "metadata", side_effect=[candidate, EXAMPLE]) as lookup, \
                    contextlib.redirect_stdout(io.StringIO()):
                r.main()
                if command == "preflight":
                    source.assert_called_once_with(candidate.tag)
                    head.assert_not_called()
                else:
                    head.assert_called_once_with("HEAD")
                    source.assert_not_called()
                tag.assert_called_once_with(EXAMPLE.tag)
                git.assert_called_once_with("merge-base", "--is-ancestor", PREVIOUS_REV, REV)
                lookup.assert_called_with(EXAMPLE.tag, revision=PREVIOUS_REV)
                fetch.assert_not_called()

    def test_pre_signing_rejects_missing_or_mismatched_history(self):
        candidate = replace(EXAMPLE, version="1.1.0", build=3, previous=(EXAMPLE.version, EXAMPLE.build))
        history = json.loads(EXAMPLE.extensions.raw)
        history["zen"]["1.10.0"]["popup.js"] = "f" * 64
        rewritten = ext.Index(json.dumps(history).encode())
        with patch.object(r, "git"), patch.object(r, "metadata", return_value=EXAMPLE), \
                patch.object(r, "tagged_commit", return_value=PREVIOUS_REV) as tag, patch.object(r, "fetch") as fetch:
            for changed in (replace(candidate, previous=None), replace(candidate, previous=(EXAMPLE.version, 2)),
                            replace(candidate, fingerprint="B" * 64), replace(candidate, extensions=rewritten)):
                self.assertRaises(r.ReleaseError, r.check_history, changed, REV)
            tag.side_effect = r.ReleaseError("missing tag")
            self.assertRaises(r.ReleaseError, r.check_history, candidate, REV)
            fetch.assert_not_called()

    def test_verify_uses_immutable_tag_contents_and_remote_sha_instead_of_head(self):
        data = {"CHANGELOG.md": CHANGELOG.encode(), "Resources/Info.plist": plistlib.dumps(INFO),
                "Resources/ReleaseSigner.sha256": b"A" * 64}
        data.update({"Extensions/" + path: value for path, value in EXTENSIONS.items()})
        def fake_git(command, *args):
            if command == "rev-parse":
                self.assertEqual(args[-1], "refs/tags/v1.0.0^{commit}")
                return REV.encode()
            self.assertEqual(command, "show")
            commit, name = args[0].split(":")
            self.assertEqual(commit, REV)
            return data[name]
        tag = {"ref": "refs/tags/v1.0.0", "object": {"type": "commit", "sha": REV}}
        files = sample_files()
        requests = []

        def anonymous(url):
            requests.append(url)
            return json.dumps(sample_latest(files) if url == r.API + "/releases/latest" else tag).encode()

        with patch.object(r, "git", side_effect=fake_git), patch.object(r, "fetch", side_effect=anonymous), \
                patch.object(r, "verify_public", return_value=files) as verify:
            r.verify_tag(EXAMPLE.tag)
            self.assertEqual(requests.count(r.API + "/releases/latest"), 2)
            self.assertEqual(verify.call_args.args[1], REV)
            self.assertEqual(verify.call_args.args[0].changes, ("合成样例",))
            self.assertEqual(verify.call_args.args[0].extensions.raw, EXTENSIONS[ext.LEDGER])
        with patch.object(r, "tagged_commit", return_value=REV), patch.object(r, "remote_commit", return_value=PREVIOUS_REV), \
                patch.object(r, "verify_public") as verify:
            self.assertRaises(r.ReleaseError, r.verify_tag, EXAMPLE.tag)
            verify.assert_not_called()

    def test_verify_rejects_moved_remote_or_local_tag_after_download(self):
        files = sample_files()
        for local, remote in ((PREVIOUS_REV, REV), (REV, PREVIOUS_REV)):
            with self.subTest(local=local), patch.object(r, "metadata", return_value=EXAMPLE), \
                    patch.object(r, "tagged_commit", side_effect=[REV, local]), \
                    patch.object(r, "remote_commit", side_effect=[REV, remote]), \
                    patch.object(r, "fetch", return_value=json.dumps(sample_latest(files)).encode()), \
                    patch.object(r, "verify_public", return_value=files) as verify:
                with self.assertRaisesRegex(r.ReleaseError, "下载期间标签已移动"):
                    r.verify_tag(EXAMPLE.tag)
                verify.assert_called_once_with(EXAMPLE, REV)

    def test_verify_rejects_stale_or_inconsistent_latest_api_before_and_after_download(self):
        files = sample_files()
        good = sample_latest(files)
        wrong = sample_latest(files)
        wrong["assets"][0]["digest"] = "sha256:" + "0" * 64
        for delta in ({"id": 43}, {"tag_name": "v0.9.0"}, {"draft": True}, {"prerelease": True},
                      {"assets": []}, {"body": "changed"}, wrong):
            bad = {**good, **delta}
            for pair in ((bad, good), (good, bad)):
                with self.subTest(fields=list(delta), before=pair[0] is bad), \
                        patch.object(r, "metadata", return_value=EXAMPLE), \
                        patch.object(r, "tagged_commit", return_value=REV), patch.object(r, "remote_commit", return_value=REV), \
                        patch.object(r, "fetch", side_effect=[json.dumps(record).encode() for record in pair]), \
                        patch.object(r, "verify_public", return_value=files):
                    self.assertRaises(r.ReleaseError, r.verify_tag, EXAMPLE.tag)

    def test_changelog_increasing_without_history_leakage(self):
        new = "## 1.0.1 (2) · 2026-12-31\n\n- New only\n"
        self.assertEqual(r.changelog(new + CHANGELOG, "1.0.1", 2)[1:], (("New only",), ("1.0.0", 1)))
        self.assertIsNone(r.changelog(CHANGELOG, "1.0.0", 1)[2])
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

    def test_only_checks_alternate_hosts_and_signing_stays_on_apple_silicon(self):
        ci = (r.ROOT / ".github/workflows/ci.yml").read_text()
        jobs = re.split(r"^  ([\w-]+):\n", ci.partition("\njobs:\n")[2], flags=re.M)
        self.assertEqual(jobs[1::2], ["check", "release", "rehearse"])
        check, release, rehearse = jobs[2::2]
        match = re.search(r"^    runs-on: >-\n((?:      .+\n)+)", check, re.M)
        self.assertIsNotNone(match)
        odd = " || ".join(f"endsWith(github.run_attempt, '{digit}')" for digit in "13579")
        self.assertEqual(" ".join(match[1].split()), "${{ (" + odd + ") && 'macos-26-intel' || 'macos-26' }}")
        self.assertEqual(ci.count("runs-on:"), 3)
        self.assertEqual(check.count("github.run_attempt"), 5)
        for name, body in (("release", release), ("rehearse", rehearse)):
            with self.subTest(job=name):
                self.assertEqual(re.findall(r"^    runs-on: (.*)$", body, re.M), ["macos-26"])
                self.assertNotIn("github.run_attempt", body.split("\n    steps:\n")[0])

    def test_public_verification_dispatch_is_read_only_and_excludes_signing(self):
        ci = (r.ROOT / ".github/workflows/ci.yml").read_text()
        check, signing = ci.split("\n  release:\n")
        release, rehearsal = signing.split("\n  rehearse:\n")
        self.assertIn("permissions:\n  contents: read", check)
        self.assertIn("verify_tag:", check)
        self.assertIn("default: ''", check)
        self.assertIn("fetch-depth: ${{ inputs.verify_tag != '' && '0' || '1' }}", check)
        self.assertIn("if: github.event_name == 'workflow_dispatch' && inputs.verify_tag != ''", check)
        self.assertIn("TWIN_VERIFY_TAG: ${{ inputs.verify_tag }}", check)
        self.assertIn('test "$GITHUB_REF" = refs/heads/main', check)
        self.assertIn('test "$GITHUB_REPOSITORY" = cyruss648/twinsync', check)
        self.assertIn("${{ inputs.verify_tag != '' && '-verify' || '' }}", check)
        self.assertIn('python3 -I -B Scripts/release.py verify --tag "$TWIN_VERIFY_TAG"', check)
        for forbidden in ("contents: write", "secrets.", "github.token", "release.py publish",
                          "Scripts/sign.py", "git push", "release.py verify --tag ${{"):
            self.assertNotIn(forbidden, check)
        self.assertIn("github.event_name == 'push'", release)
        self.assertIn("inputs.verify_tag == ''", rehearsal)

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
                                              'release.py preflight --tag "$GITHUB_REF_NAME"',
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
        for forbidden in ("publish", "contents: write", "GH_TOKEN", "github.token",
                          "git tag ", "git push", "secrets."):
            self.assertNotIn(forbidden, rehearsal)
        aliases = ["full_checkout", "zen_source", "zen_sign", "zen_verify",
                   "stage", "sign", "launch", "prepare", "verify_packaged"]
        self.assertEqual(re.findall(r"^      - &(\w+)$", release, re.M), aliases)
        self.assertEqual(re.findall(r"^      - \*(\w+)$", rehearsal, re.M), aliases)
        history = rehearsal.index('release.py check-history --tag "v$version"')
        self.assertLess(rehearsal.index('git status --porcelain'), history)
        self.assertLess(history, rehearsal.index('- *zen_source'))

    def test_amo_submission_is_explicit_and_secrets_are_isolated(self):
        ci = (r.ROOT / ".github/workflows/ci.yml").read_text()
        check, signing = ci.split("\n  release:\n")
        release, rehearsal = signing.split("\n  rehearse:\n")
        self.assertRegex(check, r"sign_zen:\n[^\n]+\n        type: boolean\n        required: false\n        default: false")
        self.assertNotIn("AMO_JWT_", check)
        self.assertIn("inputs.verify_tag == ''", rehearsal)
        self.assertIn("cancel-in-progress: false", release)
        self.assertIn("concurrency: *signing_queue", rehearsal)
        steps = re.split(r"\n      - (?:name: |&\w+\n        name: )", release)
        amo, = [s for s in steps if "AMO_JWT_" in s]
        for key in ("AMO_JWT_ISSUER", "AMO_JWT_SECRET"):
            self.assertIn(key + ": ${{ secrets." + key + " }}", amo)
        self.assertIn("github.event_name == 'push' && github.ref_type == 'tag' || inputs.sign_zen == true", amo)
        self.assertIn('if [[ "$ALLOW_SUBMIT" == true ]]; then args+=(--allow-submit); fi', amo)
        self.assertEqual(amo.count("secrets."), 2)
        self.assertEqual(amo.count("Scripts/"), 1)
        self.assertIn("python3 -I -B Scripts/zen_amo.py", amo)
        self.assertNotIn("github.token", amo)
        self.assertIn("TWIN_ZEN_XPI: ${{ runner.temp }}/TwinSync-Zen.xpi", release)
        order = [release.index(text) for text in ("release.py preflight", "zen_package.py build", "zen_amo.py",
                    "zen_package.py verify", "Scripts/build.sh", "Scripts/sign.py", "release.py publish")]
        self.assertEqual(order, sorted(order))
        self.assertIn("id: publish", release)
        self.assertIn("if: failure() && steps.publish.outcome == 'failure'", release)
        self.assertIn("uses: actions/upload-artifact@", release)
        self.assertIn("retention-days: 3", release)
        self.assertIn("if: inputs.sign_zen == true\n        uses: actions/upload-artifact@", rehearsal)
        self.assertEqual(rehearsal.count("upload-artifact"), 1)
        self.assertIn("path: ${{ runner.temp }}/TwinSync-Zen.xpi\n", rehearsal)
        self.assertIn("retention-days: 1", rehearsal)
        self.assertLess(rehearsal.index("- *zen_verify"), rehearsal.index("upload-artifact"))


class ExtensionHistoryTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        for name, data in EXTENSIONS.items():
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
        self.registry = self.root / ext.LEDGER

    def change_version(self, side, version):
        path = self.root / side / "manifest.json"
        manifest = json.loads(path.read_bytes())
        manifest["version"] = version
        path.write_bytes(json.dumps(manifest).encode())

    def test_independent_browser_versions_allow_a_single_manifest_to_advance(self):
        self.assertEqual(ext.record(self.root).raw, EXTENSIONS[ext.LEDGER])
        self.change_version("chrome", "3.1.3")
        with self.assertRaises(ext.ExtensionError):
            ext.from_source(lambda name: ext.read(self.root / name))
        result = ext.record(self.root)
        result.check_successor(EXAMPLE.extensions)
        self.assertEqual(result.current("chrome"), "3.1.3")
        self.assertEqual(result.current("zen"), "1.10.0")
        self.assertEqual(result.history["zen"], EXAMPLE.extensions.history["zen"])
        self.assertEqual(ext.record(self.root).raw, self.registry.read_bytes())
        self.change_version("chrome", "3.1.2")
        self.assertRaises(ext.ExtensionError, ext.record, self.root)
        self.assertEqual(self.registry.read_bytes(), result.raw)

    def test_shared_asset_changes_require_both_versions_and_no_partial_write(self):
        (self.root / "shared/popup.js").write_bytes(b"changed")
        self.assertRaises(ext.ExtensionError, ext.record, self.root)
        self.change_version("chrome", "3.1.3")
        self.assertRaises(ext.ExtensionError, ext.record, self.root)
        self.assertEqual(self.registry.read_bytes(), EXTENSIONS[ext.LEDGER])
        self.change_version("zen", "1.11.0")
        result = ext.record(self.root)
        result.check_successor(EXAMPLE.extensions)
        self.assertEqual(result.current("zen"), "1.11.0")
        for side in ext.SIDES:
            self.assertEqual(result.history[side][result.current(side)]["popup.js"], r.digest(b"changed"))

    def test_strict_index_schema_and_published_history(self):
        raw = EXTENSIONS[ext.LEDGER]
        for malformed in (b"{}", b"[]", b'{"chrome":{},' + raw[1:],
                          raw.replace(b'"manifest.json":', b'"other.json":', 1)):
            self.assertRaises(ext.ExtensionError, ext.Index, malformed)
        for value in ("A" * 64, "a" * 63, [], False):
            history = json.loads(raw)
            history["chrome"]["3.1.2"]["manifest.json"] = value
            self.assertRaises(ext.ExtensionError, ext.Index, json.dumps(history).encode())
        for version in ext.LEGACY:
            history = json.loads(raw)
            history["zen"][version]["background.js"] = "a" * 64
            self.assertRaises(ext.ExtensionError, ext.Index, json.dumps(history).encode())
            del history["zen"][version]
            self.assertRaises(ext.ExtensionError, ext.Index, json.dumps(history).encode())

    def test_manifest_identity_and_numeric_versions_are_required(self):
        for side in ext.SIDES:
            for bad in ("01.0.0", "65536.0.0", "0.0.0", "2.3.4\n", "../3", True, None):
                self.change_version(side, bad)
                self.assertRaises(ext.ExtensionError, ext.record, self.root)
            name = side + "/manifest.json"
            (self.root / name).write_bytes(EXTENSIONS[name])
        (self.root / "zen/manifest.json").write_bytes(EXTENSIONS["chrome/manifest.json"])
        self.assertRaises(ext.ExtensionError, ext.record, self.root)
        self.assertEqual(self.registry.read_bytes(), EXTENSIONS[ext.LEDGER])

    def test_registry_must_keep_the_previous_release_and_only_add_the_actual_version(self):
        old = EXAMPLE.extensions
        for change in ("modify", "delete", "insert"):
            data = json.loads(old.raw)
            records = data["chrome"]
            records["4.0.0"] = dict(records["3.1.2"])
            if change == "modify":
                records["3.1.2"]["popup.js"] = "b" * 64
            elif change == "delete":
                del records["3.1.2"]
            else:
                records["3.1.5"] = dict(records["3.1.2"])
            candidate = ext.Index(json.dumps(data).encode())
            self.assertRaises(ext.ExtensionError, candidate.check_successor, old)

    def test_archived_extension_bytes_are_verified_without_extracting(self):
        archive = self.root / "test.zip"
        for invalid in (None, "missing-index", "altered", "extra"):
            with zipfile.ZipFile(archive, "w") as stream:
                prefix = r.APP + "/Contents/Resources/Extensions/"
                if invalid != "missing-index":
                    stream.writestr(prefix + ext.LEDGER, EXTENSIONS[ext.LEDGER])
                for side in ext.SIDES:
                    for name in ext.FILES:
                        data = EXTENSIONS[ext.source_path(side, name)]
                        if invalid == "altered" and name == "fill.js":
                            data += b"!"
                        stream.writestr(prefix + side + "/" + name, data)
                if invalid == "extra":
                    stream.writestr(prefix + "chrome/extra.js", b"extra")
            if invalid:
                self.assertRaises(ext.ExtensionError, ext.verify_archive, archive, EXAMPLE.extensions)
            else:
                actual = ext.verify_archive(archive, EXAMPLE.extensions)
                self.assertEqual(actual.raw, EXAMPLE.extensions.raw)

    def test_original_pre_registry_tag_and_archive_use_the_same_pinned_files(self):
        # Only the test pin changes. Neither the old tree nor the ZIP has a ledger.
        version = "1.0.2"
        history = json.loads(EXTENSIONS[ext.LEDGER])
        original = {}
        archive = io.BytesIO()
        with zipfile.ZipFile(archive, "w") as stream:
            for side in ext.SIDES:
                self.change_version(side, version)
                hashes = {}
                for name in ext.FILES:
                    data = (self.root / ext.source_path(side, name)).read_bytes()
                    stream.writestr(f"{r.APP}/Contents/Resources/Extensions/{side}/{name}", data)
                    hashes[name] = r.digest(data)
                history[side][version] = original[side] = hashes
        pin = r.digest(json.dumps(original, sort_keys=True, separators=(",", ":")).encode())
        self.registry.unlink()
        with patch.dict(ext.LEGACY, {version: pin}):
            expected = ext.Index(json.dumps(history).encode())
            tagged = ext.from_source(lambda name: ext.read(self.root / name), legacy=version)
            expected.check_successor(tagged)
            self.assertIsNone(tagged.raw)
            self.assertEqual(ext.verify_archive(archive, expected).history, tagged.history)
            (self.root / "shared/fill.js").write_bytes(b"changed")
            self.assertRaises(ext.ExtensionError, ext.from_source, lambda name: ext.read(self.root / name), legacy=version)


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
        assets = contents / "Resources/Extensions"
        for side in ext.SIDES:
            (assets / side).mkdir(parents=True)
            for name in ext.FILES:
                (assets / side / name).write_bytes(EXTENSIONS[ext.source_path(side, name)])
        (assets / ext.LEDGER).write_bytes(EXTENSIONS[ext.LEDGER])
        framework = contents / "Frameworks/Sparkle.framework"
        (framework / "Versions/B/Resources").mkdir(parents=True)
        (framework / "Versions/B/Resources/Info.plist").write_bytes(plistlib.dumps({"CFBundleShortVersionString": r.SPARKLE}))
        (framework / "Versions/B/Sparkle").write_bytes(b"synthetic")
        (framework / "Versions/Current").symlink_to("B")
        (framework / "Resources").symlink_to("Versions/Current/Resources")
        (framework / "Sparkle").symlink_to("Versions/Current/Sparkle")

    def test_release_verifies_installed_extension_files_and_exact_ledger(self):
        root = self.app / "Contents/Resources/Extensions"
        ext.check_bundle(root, EXAMPLE.extensions)
        for name in (ext.LEDGER, "chrome/manifest.json", "zen/popup.js"):
            path = root / name
            data = path.read_bytes()
            for replacement in (None, data + b" "):
                if replacement is None:
                    path.unlink()
                else:
                    path.write_bytes(replacement)
                with patch.object(r, "run") as external:
                    self.assertRaises(r.ReleaseError, r.check_app, self.app, EXAMPLE, REV)
                    external.assert_not_called()
            path.write_bytes(data)
        (root / "chrome/extra.js").write_bytes(b"extra")
        self.assertRaises(ext.ExtensionError, ext.check_bundle, root, EXAMPLE.extensions)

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

    def test_xpi_mandatory_only_for_new_releases(self):
        release = replace(EXAMPLE, version="1.2.0")
        self.assertIsNone(EXAMPLE.xpi)
        for version, build in (("1.1.0", 3), ("1.1.1", 4)):
            prior = replace(EXAMPLE, version=version, build=build)
            self.assertIsNone(prior.xpi)
            self.assertEqual(set(prior.names),
                             {"TwinSync-" + version + "-macOS.zip", "SHA256SUMS", "RELEASE_NOTES.md", "appcast.xml"})
        self.assertEqual(release.xpi, "TwinSync-Zen-1.10.0.xpi")
        self.assertEqual(len(set(release.names)), 6)
        self.assertEqual(len(set(EXAMPLE.names)), 4)
        target = self.app / "Contents/Resources" / r.zen.BUNDLED
        target.write_bytes(b"unsigned")
        with self.assertRaisesRegex(r.ReleaseError, "旧版"):
            r.check_app(self.app, EXAMPLE, REV)
        info = self.app / "Contents/Info.plist"
        info.write_bytes(plistlib.dumps(dict(INFO, CFBundleShortVersionString=release.version)))
        with self.assertRaisesRegex(r.ReleaseError, "XPI"):
            r.check_app(self.app, release, REV)
        target.unlink()
        with self.assertRaisesRegex(r.ReleaseError, "缺少所需文件"):
            r.check_app(self.app, release, REV)

    def test_archived_xpi_and_tag_specific_update_json_are_tied_to_app(self):
        if not Path("/usr/bin/ditto").exists():
            self.skipTest("Requires the macOS archiver")
        release = replace(EXAMPLE, version="1.2.0")
        out = self.tmp / "distribution"
        xpi = b"synthetic signed file"
        (self.app / "Contents/Resources" / r.zen.BUNDLED).write_bytes(xpi)

        def mock_sign(tool, path, secret):
            if path.suffix == ".xml":
                path.write_bytes(signed(path.read_bytes()))
            else:
                return SIG

        with patch.object(r.os, "environ", {"SPARKLE_PRIVATE_KEY": "synthetic", "TWIN_BUILD_ROOT": str(self.tmp)}), \
                patch.object(r, "signer_path"), patch.object(r, "check_app"), patch.object(r, "sign", side_effect=mock_sign), \
                patch.object(r, "commit_of", return_value=REV), patch.object(r, "verify_signature"), \
                contextlib.redirect_stdout(io.StringIO()):
            r.prepare(self.app, out, release)
            files = r.verify_files(out, release, REV)
            self.assertEqual(files[release.xpi], xpi)
            self.assertEqual(len(files["SHA256SUMS"].splitlines()), 5)
            self.assertIn(release.url(release.xpi).encode(), files["RELEASE_NOTES.md"])
            for key in (release.xpi, r.zen.FEED_NAME):
                with self.subTest(key=key):
                    bad = dict(files)
                    bad[key] += b"tampered"
                    (out / key).write_bytes(bad[key])
                    (out / "SHA256SUMS").write_bytes(r.checksums(bad))
                    with self.assertRaisesRegex(r.ReleaseError, "XPI|Zen 更新目录"):
                        r.verify_files(out, release, REV)
                    (out / key).write_bytes(files[key])
                    (out / "SHA256SUMS").write_bytes(files["SHA256SUMS"])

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
        self.target = EXAMPLE
        self.media = {}

    def __call__(self, url, *, token, method="GET", payload=None, **kwargs):
        if method != "GET":
            self.writes.append((method, url))
        if token != "fake-token":
            raise AssertionError("Unexpected token")
        if url.endswith("/git/ref/tags/" + self.target.tag):
            result = {"ref": "refs/tags/" + self.target.tag, "object": {"type": "commit", "sha": self.commit}}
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
            self.media[name] = kwargs["mime"]
            result = {"name": name, "size": len(payload), "digest": "sha256:" + r.digest(payload), "state": "uploaded"}
            self.release["assets"].append(result)
        elif url == r.API + "/releases/17" and method == "PATCH":
            if len(self.release["assets"]) != len(self.target.names) or not self.release["draft"]:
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

    def test_all_six_assets_publish_together_and_uncertain_results_are_reconciled(self):
        release = replace(EXAMPLE, version="1.2.0")
        files = sample_files(release)
        publisher = r.Publisher(release, REV, files, "fake-token")
        self.server.target = release
        self.server.lose_responses = True
        publisher.publish()
        self.assertFalse(self.server.release["draft"])
        self.assertEqual(self.server.media[release.xpi], "application/x-xpinstall")
        self.assertEqual(self.server.media[r.zen.FEED_NAME], "application/json")
        self.assertEqual(set(self.server.media), set(release.names))
        self.assertEqual([m for m, _ in self.server.writes], ["POST"] * 7 + ["PATCH"])
        publisher.publish()
        self.assertEqual(len(self.server.writes), 8)

    def test_both_latest_feeds_must_match_one_anonymous_round(self):
        release = replace(EXAMPLE, version="1.2.0")
        files = sample_files(release)
        calls = []

        def anonymous(url, *, limit):
            calls.append(url)
            if url == r.zen.FEED and calls.count(url) == 1:
                return b"old Zen update"
            return files[url.split("/")[-1]]

        with patch.object(r, "fetch", side_effect=anonymous):
            self.assertEqual(r.verify_public(release, REV, files), files)
        self.assertEqual(calls[:4], [r.FEED, r.zen.FEED] * 2)
        self.assertCountEqual(calls[4:], [release.url(name) for name in release.names])
        self.assertFalse(self.server.writes)
        with patch.object(r, "fetch", side_effect=lambda url, **k: b"wrong" if url == r.zen.FEED
                          else files[url.split("/")[-1]]), patch.object(r, "verify_files") as verify:
            self.assertRaises(r.RequestError, r.verify_public, release, REV)
            verify.assert_not_called()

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
        self.publisher.release = replace(EXAMPLE, build=2, previous=(prior.version, prior.build))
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

    def test_history_rewrite_is_rejected_before_any_draft_or_attachment_write(self):
        prior, _ = self.previous()
        history = json.loads(prior.extensions.raw)
        history["chrome"]["3.1.2"]["popup.css"] = "0" * 64
        rewritten = ext.Index(json.dumps(history).encode())
        self.publisher.release = replace(self.publisher.release, extensions=rewritten)
        with patch.object(r, "tagged_commit", return_value=PREVIOUS_REV), patch.object(r, "git"), \
                patch.object(r, "metadata", return_value=prior), patch.object(r, "verify_public") as verify:
            with self.assertRaisesRegex(r.ReleaseError, "扩展记录"):
                self.publisher.publish()
            verify.assert_not_called()
            self.assertFalse(self.server.writes)

    def test_older_changelog_entry_cannot_override_the_actual_public_release(self):
        prior, _ = self.previous()
        self.publisher.release = replace(self.publisher.release, previous=("0.8.0", 1))
        with patch.object(r, "tagged_commit", return_value=PREVIOUS_REV) as tag, patch.object(r, "git"), \
                patch.object(r, "metadata", return_value=prior), patch.object(r, "verify_public") as verify:
            with self.assertRaisesRegex(r.ReleaseError, "CHANGELOG"):
                self.publisher.publish()
            tag.assert_called_once_with(prior.tag)
            verify.assert_not_called()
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

    def test_post_publish_waits_for_latest_before_downloading_assets(self):
        calls = []

        def public(url, *, limit):
            calls.append(url)
            if len(calls) <= 6:
                return b"stale feed"
            return self.files[url.split("/")[-1]]

        with patch.object(r, "fetch", side_effect=public), patch.object(r.time, "sleep") as sleep:
            r.verify_public(EXAMPLE, REV, self.files)
        self.assertEqual(calls[:7], [r.FEED] * 7)
        self.assertCountEqual(calls[7:], [EXAMPLE.url(name) for name in self.files])
        self.assertEqual([c.args[0] for c in sleep.call_args_list], [2, 5, 10, 20, 40, 60])
        self.assertFalse(self.server.writes)

    def test_post_publish_requires_a_complete_matching_pass(self):
        calls = []

        def inconsistent(url, *, limit):
            calls.append(url)
            if url == EXAMPLE.url(EXAMPLE.archive) or calls.count(r.FEED) > 1:
                return b"private-response"
            return self.files[url.split("/")[-1]]

        with patch.object(r, "fetch", side_effect=inconsistent), patch.object(r.time, "sleep") as sleep, \
                contextlib.redirect_stderr(io.StringIO()) as log:
            with self.assertRaisesRegex(r.RequestError, "latest/appcast.xml"):
                r.verify_public(EXAMPLE, REV, self.files)
        self.assertEqual(calls.count(r.FEED), 10)
        self.assertEqual(calls.count(EXAMPLE.url(EXAMPLE.archive)), 1)
        self.assertEqual(sum(c.args[0] for c in sleep.call_args_list), 377)
        self.assertIn(EXAMPLE.archive, log.getvalue())
        self.assertNotIn("private-response", log.getvalue())
        self.assertFalse(self.server.writes)

    def test_post_publish_redacts_errors_and_only_extends_its_own_deadline(self):
        for expected, previous, budget in ((self.files, None, 377), (None, None, 77), (None, {}, 77)):
            with self.subTest(budget=budget, previous=previous), \
                    patch.object(r, "fetch", side_effect=r.RequestError("private-response")), \
                    patch.object(r.time, "sleep") as sleep, contextlib.redirect_stderr(io.StringIO()) as log:
                with self.assertRaises(r.RequestError) as caught:
                    r.verify_public(EXAMPLE, REV, expected, previous=previous)
                self.assertEqual(sum(c.args[0] for c in sleep.call_args_list), budget)
                self.assertNotIn("private-response", log.getvalue())
                if expected is not None:
                    self.assertIn("latest/appcast.xml", str(caught.exception))
                    self.assertNotIn("private-response", str(caught.exception))
        self.assertFalse(self.server.writes)

    def test_token_cannot_follow_a_redirect(self):
        req = urllib.request.Request(r.API + "/releases", headers={"Authorization": "Bearer synthetic"})
        self.assertRaises(r.ReleaseError, r.Redirects().redirect_request, req, None, 302, "", {}, r.FEED)
        req = urllib.request.Request(r.FEED)
        for dest in ("http://github.com/download", "https://bad.invalid/", "https://github.com.bad.invalid/"):
            self.assertRaises(r.ReleaseError, r.Redirects().redirect_request, req, None, 302, "", {}, dest)


if __name__ == "__main__":
    unittest.main(verbosity=2)
