#!/usr/bin/env python3
"""Offline distribution checks. Synthetic CMS bytes are only accepted under an explicit mock."""
import importlib.util
import io
import json
from pathlib import Path
import stat
import unittest
from unittest.mock import patch
import warnings
import zipfile

spec = importlib.util.spec_from_file_location("zen_package", Path(__file__).with_name("zen_package.py"))
z = importlib.util.module_from_spec(spec)
spec.loader.exec_module(z)
ext = z.ext
INDEX = ext.from_source(lambda name: ext.read(ext.ROOT / name))
VERSION = INDEX.current("zen")


def manifest(entries):
    return b"Manifest-Version: 1.0\n\n" + b"".join(
        b"Name: " + key.encode() + b"\nSHA256-Digest: " + z.encoded_hash(data) + b"\n\n"
        for key, data in entries.items())


def sample():
    entries = z.payload(INDEX)
    cose = manifest(entries)
    entries.update({"META-INF/cose.manifest": cose, "META-INF/cose.sig": b"test-only"})
    jar = manifest(entries)
    entries.update({"META-INF/manifest.mf": jar, "META-INF/mozilla.rsa": b"not a real signature",
                    "META-INF/mozilla.sf": b"Signature-Version: 1.0\nSHA256-Digest-Manifest: " +
                    z.encoded_hash(jar) + b"\n\n"})
    return entries


def pack(entries, *, link=None, duplicate=False):
    result = io.BytesIO()
    with zipfile.ZipFile(result, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        for name, data in entries.items():
            if name == link:
                info = zipfile.ZipInfo(name)
                info.external_attr = (stat.S_IFLNK | 0o777) << 16
                archive.writestr(info, data)
            else:
                archive.writestr(name, data)
        if duplicate:
            with warnings.catch_warnings():
                warnings.simplefilter("ignore", UserWarning)
                archive.writestr("manifest.json", entries["manifest.json"])
    return result.getvalue()


class ZenPackageTests(unittest.TestCase):
    def test_registered_zip_is_reproducible_minimal_and_contains_no_local_markers(self):
        first = z.bundle(INDEX)
        self.assertEqual(first, z.bundle(INDEX))
        self.assertEqual(z.xpi_entries(first, set(ext.FILES)), z.payload(INDEX))
        with zipfile.ZipFile(io.BytesIO(first)) as archive:
            self.assertEqual(archive.namelist(), sorted(ext.FILES))
            for entry in archive.infolist():
                self.assertEqual(entry.external_attr >> 16, 0o100644)
                self.assertEqual(entry.date_time, (1980, 1, 1, 0, 0, 0))
        self.assertNotIn(b"twinsync-managed.json", b" ".join(k.encode() for k in ext.FILES))
        self.assertRaises(z.PackageError, z.verify, first, INDEX)

    def test_required_declared_id_and_immutable_https_update_location(self):
        for k, v in (("id", "unrelated@example.test"), ("update_url", "http://example.test/feed.json"),
                     ("strict_min_version", "122.0")):
            with self.subTest(key=k):
                manifest_data = json.loads(z.payload(INDEX)["manifest.json"])
                manifest_data["browser_specific_settings"]["gecko"][k] = v
                self.assertRaises((z.PackageError, ext.ExtensionError), z.validate_manifest,
                                  json.dumps(manifest_data).encode(), VERSION)
        self.assertRaises(z.PackageError, z.validate_manifest, z.payload(INDEX)["manifest.json"], "0.0.1")

    def test_fixture_binds_jar_and_cose_files_only_with_cms_verification(self):
        entries = sample()
        with patch.object(z, "verify_cms") as verify:
            z.verify(pack(entries), INDEX)
            verify.assert_called_once_with(entries["META-INF/mozilla.rsa"], entries["META-INF/mozilla.sf"])
        with patch.object(z, "verify_cms", side_effect=z.PackageError("invalid")):
            self.assertRaises(z.PackageError, z.verify, pack(entries), INDEX)

    def test_only_mozilla_production_root_and_correct_leaf(self):
        self.assertEqual(z.sha(z.ROOT_CERT.read_bytes()), z.ROOT_HASH)
        body = b"test detached content"

        def fake(args):
            if "cms" in args:
                self.assertIn("-verify", args)
                self.assertNotIn("-noverify", args)
                self.assertEqual(args[args.index("-CAfile") + 1], z.ROOT_CERT)
                self.assertIn("-no-CApath", args)
                self.assertIn("-no-CAstore", args)
                args[args.index("-signer") + 1].write_bytes(b"BEGIN CERTIFICATE")
                return body
            return b"subject=CN=another@example.test,OU=Production,O=Addons\n"
        with patch.object(z, "openssl", return_value=Path("mock")), patch.object(z, "command", side_effect=fake):
            with self.assertRaisesRegex(z.PackageError, "ID"):
                z.verify_cms(b"fixture", body)
        with patch.object(z, "ROOT_HASH", "0" * 64), patch.object(z, "openssl") as tool:
            self.assertRaises(z.PackageError, z.verify_cms, b"fixture", body)
            tool.assert_not_called()

    def test_missing_added_or_modified_content_links_and_duplicates_rejected(self):
        entries = sample()
        with patch.object(z, "verify_cms") as verify:
            for file in entries:
                with self.subTest(name=file):
                    self.assertRaises(z.PackageError, z.verify,
                                      pack({k: data for k, data in entries.items() if k != file}), INDEX)
                    if file != "META-INF/mozilla.rsa":
                        damaged = {**entries, file: entries[file] + b"!"}
                        self.assertRaises(z.PackageError, z.verify, pack(damaged), INDEX)
            for key in ("../escape", "twinsync-managed.json", "extra.js", "META-INF/unexpected.rsa"):
                damaged = dict(entries)
                damaged[key] = damaged.pop("icon16.png")
                self.assertRaises(z.PackageError, z.verify, pack(damaged), INDEX)
            self.assertRaises(z.PackageError, z.verify, pack(entries, duplicate=True), INDEX)
            self.assertRaises(z.PackageError, z.verify, pack(entries, link="popup.js"), INDEX)
            self.assertRaises(z.PackageError, z.verify, b"PK\x03\x04invalid", INDEX)
            self.assertRaises(z.PackageError, z.verify, b"PK\x03\x04" + bytes(z.LIMIT), INDEX)
            verify.assert_not_called()

    def test_jar_digest_coverage_and_duplicate_fields(self):
        data = manifest({"a": b"one", "b": b"two"})
        digest = z.encoded_hash(b"one")
        self.assertRaises(z.PackageError, z.verify_manifest, data, {"a": b"one"})
        self.assertRaises(z.PackageError, z.verify_manifest, data.replace(b"Name: b", b"Name: a"),
                          {"a": b"one", "b": b"two"})
        self.assertRaises(z.PackageError, z.verify_manifest, data.replace(digest, digest + b"\nSHA256-Digest: " + digest),
                          {"a": b"one", "b": b"two"})

    def test_updates_pin_the_release_download_and_xpi_sha256(self):
        data = z.update_manifest("v1.2.0", "1.0.4", b"test")
        self.assertEqual(json.loads(data), {"addons": {"twinsync@local.invalid": {"updates": [{
            "version": "1.0.4",
            "update_link": "https://github.com/cyruss648/twinsync/releases/download/v1.2.0/TwinSync-Zen-1.0.4.xpi",
            "update_hash": "sha256:9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
            "applications": {"gecko": {"strict_min_version": "153.0"}}
        }]}}})
        for tag in ("v01.0.0", "main", "v1.2.3/elsewhere", "v1.0.4?x"):
            self.assertRaises(z.PackageError, z.update_manifest, tag, VERSION, b"test")
        self.assertRaises(ext.ExtensionError, z.update_manifest, "v1.2.0", "bad/1", b"test")


if __name__ == "__main__":
    unittest.main(verbosity=2)
