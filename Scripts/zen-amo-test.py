#!/usr/bin/env python3
"""Offline AMO contract tests. No developer account, browser, keychain or network."""
import base64
import contextlib
import hashlib
import hmac
import http.client
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import zipfile

spec = importlib.util.spec_from_file_location("zen_amo", Path(__file__).with_name("zen_amo.py"))
amo = importlib.util.module_from_spec(spec)
spec.loader.exec_module(amo)

VERSION = "1.0.4"
UUID = "d" * 32
UPLOAD_DETAIL = f"{amo.UPLOAD}{UUID}/"
BY_VERSION = f"{amo.ADDON}versions/{VERSION}/"
BY_ID = f"{amo.ADDON}versions/71/"
DOWNLOAD = f"/firefox/downloads/file/83/twinsync-{VERSION}.xpi"
ISSUER = "user:synthetic:42"
SECRET = "not-a-real-api-secret"
PRIVATE = "private-remote-value"
MISSING = (404, {"detail": "Not found."})


def pack(files, comment=b""):
    sink = io.BytesIO()
    with zipfile.ZipFile(sink, "w") as z:
        z.comment = comment
        for name, data in files.items():
            z.writestr(name, data)
    return sink.getvalue()


# A synthetic ZIP is sufficient for transport checks. Payload and Mozilla
# signature verification are independent of the authenticated download step.
XPI = pack({"fixture": b"synthetic"})


def version(*, status="public", file=None, **changes):
    return {"id": 71, "version": VERSION, "channel": "unlisted", "is_disabled": False,
            "file": {"id": 83, "status": status, "hash": "sha256:" + hashlib.sha256(XPI).hexdigest(),
                     "size": len(XPI), "url": "https://addons.mozilla.org" + DOWNLOAD, **(file or {})},
            **changes}


def upload(**changes):
    return {"uuid": UUID, "channel": "unlisted", "submitted": False, "version": VERSION,
            "processed": True, "valid": True, **changes}


class Response:
    def __init__(self, status, body, length=None):
        self.status = status
        self.body = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.length = str(len(self.body) if length is None else length)

    def read(self, limit):
        return self.body[:limit]

    def getheader(self, name):
        return self.length if name == "Content-Length" else None


class AMOTests(unittest.TestCase):
    def setUp(self):
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        self.dir = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="amo-offline-")))
        self.root = self.dir / "Extensions"
        self.source = self.dir / "source.zip"
        self.output = self.dir / "signed.xpi"
        self.filemap = {name: name.encode() for name in amo.FILES}
        self.manifest = {"manifest_version": 3, "version": VERSION,
                         "browser_specific_settings": {"gecko": {"id": amo.ID, "update_url": amo.FEED}}}
        self.stage()
        self.env = {"AMO_JWT_ISSUER": ISSUER, "AMO_JWT_SECRET": SECRET}
        stack.enter_context(patch.object(amo.os, "environ", self.env))
        stack.enter_context(patch.object(amo, "ROOT", self.root))
        stack.enter_context(patch("socket.create_connection", side_effect=AssertionError("No network in tests")))
        self.https = stack.enter_context(patch.object(http.client, "HTTPSConnection", autospec=True))
        self.conn = self.https.return_value
        self.now = 0
        self.delays = []
        stack.enter_context(patch.object(amo.time, "monotonic", side_effect=lambda: self.now))
        stack.enter_context(patch.object(amo.time, "sleep", side_effect=self.delay))
        self.log = io.StringIO()
        stack.enter_context(contextlib.redirect_stdout(self.log))
        stack.enter_context(contextlib.redirect_stderr(self.log))

    def stage(self):
        self.filemap["manifest.json"] = json.dumps(self.manifest).encode()
        for name, data in self.filemap.items():
            folder = self.root / ("zen" if name == "manifest.json" else "shared")
            folder.mkdir(parents=True, exist_ok=True)
            (folder / name).write_bytes(data)
        hashes = {name: hashlib.sha256(data).hexdigest() for name, data in self.filemap.items()}
        (self.root / "versions.json").write_text(json.dumps({"zen": {VERSION: hashes}}))
        self.source.write_bytes(pack(self.filemap, comment=PRIVATE.encode()))

    def delay(self, value):
        self.now += value
        self.delays.append(value)

    def replies(self, *steps):
        self.conn.getresponse.side_effect = [s if isinstance(s, Exception) else Response(*s) for s in steps]

    def run_cli(self, write=False):
        args = ["zen_amo.py", "--source", str(self.source), "--output", str(self.output)]
        if write:
            args.append("--allow-submit")
        with patch.object(amo.sys, "argv", args):
            amo.main()

    def calls(self):
        return [call.args for call in self.conn.request.call_args_list]

    def writes(self):
        return [c for c in self.calls() if c[0] != "GET"]

    def check_redaction(self, error=""):
        for text in (SECRET, ISSUER, PRIVATE, "JWT ey", "?access_token="):
            self.assertNotIn(text, self.log.getvalue() + str(error))

    def test_first_version_unlisted_only_validated_and_signed(self):
        self.replies(MISSING, (201, upload(processed=False)), (200, upload(processed=False)),
                     (200, upload()), MISSING, (201, {"guid": amo.ID, "version": version(status="unreviewed")}),
                     (200, version(status="unreviewed")), (200, version()), (200, XPI))
        self.run_cli(write=True)
        self.assertEqual(self.calls(), [("GET", BY_VERSION), ("POST", amo.UPLOAD), ("GET", UPLOAD_DETAIL),
                                        ("GET", UPLOAD_DETAIL), ("GET", BY_VERSION), ("PUT", amo.ADDON),
                                        ("GET", BY_ID), ("GET", BY_ID), ("GET", DOWNLOAD)])
        self.assertEqual(self.delays, [5, 15])
        self.assertEqual(self.output.read_bytes(), XPI)
        self.assertEqual(self.output.stat().st_mode & 0o777, 0o600)
        self.assertFalse(self.env)
        posted = self.conn.request.call_args_list[1].kwargs
        self.assertIn(b'name="channel"\r\n\r\nunlisted\r\n', posted["body"])
        self.assertIn(b'name="upload"; filename="TwinSync-Zen.zip"', posted["body"])
        self.assertNotIn(PRIVATE.encode(), posted["body"])
        boundary = posted["headers"]["Content-Type"].split("boundary=")[1].encode()
        bundle = posted["body"].split(b"--" + boundary)[2].split(b"\r\n\r\n", 1)[1][:-2]
        with zipfile.ZipFile(io.BytesIO(bundle)) as z:
            self.assertEqual({n: z.read(n) for n in z.namelist()}, self.filemap)
        self.assertEqual(json.loads(self.conn.request.call_args_list[5].kwargs["body"]),
                         {"version": {"upload": UUID}})
        self.check_redaction()

    def test_default_only_fetches_and_does_not_replay_if_missing(self):
        self.replies(MISSING)
        with self.assertRaisesRegex(amo.AMOError, "只读"):
            self.run_cli()
        self.assertEqual(self.calls(), [("GET", BY_VERSION)])
        self.assertFalse(self.output.exists())

    def test_write_option_cannot_be_abbreviated(self):
        with patch.object(amo.sys, "argv", ["zen_amo.py", "--source", str(self.source),
                                            "--output", str(self.output), "--allow"]):
            with self.assertRaises(SystemExit) as error:
                amo.main()
        self.assertEqual(error.exception.code, 2)
        self.https.assert_not_called()

    def test_default_reuses_existing_review_and_signed_version(self):
        self.replies((200, version(status="unreviewed")), (200, version(status="unreviewed")),
                     (200, version()), (200, XPI))
        self.run_cli()
        self.assertFalse(self.writes())
        self.assertEqual(self.output.read_bytes(), XPI)

    def test_existing_version_even_with_submit_allowed_only_uses_get(self):
        self.replies((200, version()), (200, version()), (200, XPI))
        self.run_cli(write=True)
        self.assertEqual(self.calls(), [("GET", BY_VERSION), ("GET", BY_ID), ("GET", DOWNLOAD)])

    def test_credentials_on_fixed_host_only_fresh_authenticated_requests(self):
        self.replies((200, version()), (200, version()), (200, XPI))
        self.run_cli()
        seen = set()
        for created, call in zip(self.https.call_args_list, self.conn.request.call_args_list):
            self.assertEqual(created.args, ("addons.mozilla.org",))
            self.assertGreater(created.kwargs["timeout"], 0)
            method, path = call.args
            self.assertEqual(method, "GET")
            self.assertTrue(path.startswith("/"))
            self.assertNotIn("?", path)
            auth = call.kwargs["headers"]["Authorization"]
            self.assertTrue(auth.startswith("JWT "))
            raw, sig = auth[4:].rsplit(".", 1)
            self.assertEqual(base64.urlsafe_b64decode(sig + "=="), hmac.digest(SECRET.encode(), raw.encode(), "sha256"))
            header, payload = [json.loads(base64.urlsafe_b64decode(p + "==")) for p in raw.split(".")]
            self.assertEqual(header["alg"], "HS256")
            self.assertEqual(payload["iss"], ISSUER)
            self.assertTrue(0 < payload["exp"] - payload["iat"] <= 300)
            self.assertNotIn(payload["jti"], seen)
            seen.add(payload["jti"])
        self.assertEqual(len(seen), 3)
        self.check_redaction()

    def test_concurrent_version_appearing_during_upload_is_reused(self):
        self.replies(MISSING, (201, upload()), (200, upload()), (200, version()), (200, version()), (200, XPI))
        self.run_cli(write=True)
        self.assertEqual(self.writes(), [("POST", amo.UPLOAD)])

    def test_ambiguous_put_reconciles_original_without_resubmitting(self):
        self.replies(MISSING, (201, upload()), (200, upload()), MISSING, TimeoutError(PRIVATE),
                     MISSING, (200, version()), (200, version()), (200, XPI))
        self.run_cli(write=True)
        self.assertEqual(self.writes(), [("POST", amo.UPLOAD), ("PUT", amo.ADDON)])
        self.assertEqual(self.output.read_bytes(), XPI)
        self.check_redaction()

    def test_ambiguous_put_which_cannot_be_reconciled_stops(self):
        self.replies(MISSING, (201, upload()), (200, upload()), MISSING, (503, {"error": PRIVATE}), *([MISSING] * 4))
        with self.assertRaisesRegex(amo.AMOError, "未重发") as error:
            self.run_cli(write=True)
        self.assertEqual(self.writes(), [("POST", amo.UPLOAD), ("PUT", amo.ADDON)])
        self.assertFalse(self.output.exists())
        self.check_redaction(error.exception)

    def test_lost_upload_response_does_not_send_a_second_post_or_put(self):
        self.replies(MISSING, ConnectionResetError(PRIVATE))
        with self.assertRaisesRegex(amo.AMOError, "未重试上传") as error:
            self.run_cli(write=True)
        self.assertEqual(self.writes(), [("POST", amo.UPLOAD)])
        self.check_redaction(error.exception)

    def test_retries_only_transient_reads_and_keeps_errors_private(self):
        self.replies((429, {"detail": PRIVATE}), (503, {}), http.client.IncompleteRead(PRIVATE.encode()),
                     (200, version()), (200, version()), (200, XPI))
        self.run_cli(write=True)
        self.assertEqual(self.delays, [3, 10, 30])
        self.assertFalse(self.writes())
        self.check_redaction()

    def test_an_error_cannot_authorize_a_new_submission(self):
        client = amo.Client(allow_submit=True)
        for code in (401, 403, 404, 410, 429, 500):
            with self.subTest(code=code):
                self.replies(*([(code, {"error": PRIVATE})] * 4))
                with self.assertRaises(amo.AMOError) as error:
                    client.sign(VERSION, b"fixture")
                self.check_redaction(error.exception)
        self.assertFalse(self.writes())

    def test_not_found_without_a_known_amo_record_is_not_permission_to_submit(self):
        self.replies((404, {"detail": PRIVATE}))
        with self.assertRaises(amo.AMOError) as error:
            self.run_cli(write=True)
        self.assertFalse(self.writes())
        self.check_redaction(error.exception)

    def test_no_public_version_can_be_confirmed_after_a_put(self):
        self.replies(MISSING, (201, upload()), (200, upload()), MISSING,
                     (201, {"guid": amo.ID, "version": version(channel="listed")}))
        with self.assertRaisesRegex(amo.AMOError, "渠道"):
            self.run_cli(write=True)
        self.assertEqual(self.writes(), [("POST", amo.UPLOAD), ("PUT", amo.ADDON)])
        self.assertFalse(self.output.exists())

    def test_version_channel_identity_and_author_must_match(self):
        client = amo.Client(allow_submit=True)
        for record in (version(channel="listed"), version(channel="enterprise"), version(version="9.9.9"),
                       version(is_disabled=True), version(id=False), version(id=None)):
            with self.subTest(channel=record["channel"], version=record["version"]):
                self.replies((200, record))
                self.assertRaises(amo.AMOError, client.sign, VERSION, b"fixture")
        self.assertFalse(self.writes())

    def test_rejected_or_changed_version_never_downloaded(self):
        client = amo.Client(allow_submit=True)
        for record in (version(status="disabled"), version(status=PRIVATE), version(channel="listed"), version(id=72)):
            self.replies((200, version()), (200, record))
            with self.assertRaises(amo.AMOError) as error:
                client.sign(VERSION, b"fixture")
            self.check_redaction(error.exception)
        self.assertFalse(self.writes())
        self.assertNotIn(("GET", DOWNLOAD), self.calls())

    def test_validation_failure_or_wrong_upload_identity_prevents_submission(self):
        client = amo.Client(allow_submit=True)
        for response in (upload(channel="listed"), upload(uuid=PRIVATE), upload(version="9.9.9"),
                         upload(submitted=True), upload(valid=False, validation=PRIVATE)):
            self.replies(MISSING, (201, upload()), (200, response))
            with self.assertRaises(amo.AMOError) as error:
                client.sign(VERSION, b"fixture")
            self.check_redaction(error.exception)
        self.assertEqual(self.writes(), [("POST", amo.UPLOAD)] * 5)

    def test_pending_validation_times_out_without_creating_version(self):
        self.replies(MISSING, (201, upload()), *([(200, upload(processed=False))] * 2))
        with patch.object(amo, "VALIDATION_TIMEOUT", 5), self.assertRaisesRegex(amo.AMOError, "验证超时"):
            self.run_cli(write=True)
        self.assertEqual(self.writes(), [("POST", amo.UPLOAD)])

    def test_pending_review_can_be_resumed_by_read_only_invocation(self):
        self.replies(*([(200, version(status="unreviewed"))] * 3))
        with patch.object(amo, "APPROVAL_TIMEOUT", 15), self.assertRaisesRegex(amo.AMOError, "71.*等待审核"):
            self.run_cli(write=True)
        self.assertFalse(self.writes())
        self.assertFalse(self.output.exists())

    def test_reject_wrong_host_file_id_and_secret_bearing_download_urls(self):
        client = amo.Client()
        for url in ("https://addons.mozilla.org.invalid" + DOWNLOAD, "http://addons.mozilla.org" + DOWNLOAD,
                    "https://third.invalid" + DOWNLOAD, "https://addons.mozilla.org@third.invalid" + DOWNLOAD,
                    "https://addons.mozilla.org" + DOWNLOAD + "?access_token=" + PRIVATE,
                    "https://addons.mozilla.org" + DOWNLOAD.replace("83", "84"),
                    "https://addons.mozilla.org/api/v5/accounts/profile/"):
            self.replies((200, version()), (200, version(file={"url": url})))
            with self.assertRaises(amo.AMOError) as error:
                client.sign(VERSION, b"fixture")
            self.check_redaction(error.exception)
        self.assertEqual({path for _, path in self.calls()}, {BY_VERSION, BY_ID})

    def test_no_authorization_redirect_or_unverified_download(self):
        client = amo.Client()
        for response in [(302, {"location": PRIVATE}), (200, XPI[:-1]), (200, b"#" * len(XPI))]:
            self.replies((200, version()), (200, version()), response)
            with self.assertRaises(amo.AMOError) as error:
                client.sign(VERSION, b"fixture")
            self.assertEqual(self.calls()[-1], ("GET", DOWNLOAD))
            self.check_redaction(error.exception)
        self.assertEqual(len(self.calls()), 9)

    def test_hash_and_size_are_required(self):
        client = amo.Client()
        for change in ({"size": -1}, {"size": amo.MAX_XPI + 1}, {"hash": None}, {"hash": "sha256:" + "0" * 64}):
            self.replies((200, version()), (200, version(file=change)), (200, XPI))
            self.assertRaises(amo.AMOError, client.sign, VERSION, b"fixture")
        self.assertFalse(self.output.exists())

    def test_wrong_source_or_identity_fails_before_network(self):
        for data in ({**self.filemap, "twinsync-managed.json": b"{}"}, {**self.filemap, "popup.js": b""}):
            self.source.write_bytes(pack(data))
            self.assertRaises(amo.AMOError, self.run_cli, True)
        self.manifest["browser_specific_settings"]["gecko"]["id"] = "other@example.org"
        self.stage()
        self.assertRaises(amo.AMOError, self.run_cli, True)
        self.manifest["browser_specific_settings"]["gecko"] = {"id": amo.ID, "update_url": "http://example.org"}
        self.stage()
        self.assertRaises(amo.AMOError, self.run_cli, True)
        self.https.assert_not_called()

    def test_output_never_overwritten_or_followed(self):
        self.output.write_bytes(b"keep")
        self.assertRaises(amo.AMOError, self.run_cli, True)
        self.assertEqual(self.output.read_bytes(), b"keep")
        self.output.unlink()
        self.output.symlink_to(self.source)
        self.assertRaises(amo.AMOError, self.run_cli, True)
        self.https.assert_not_called()

    def test_missing_credentials_block_before_network(self):
        self.env.pop("AMO_JWT_SECRET")
        with self.assertRaisesRegex(amo.AMOError, "AMO_JWT_SECRET"):
            self.run_cli(write=True)
        self.https.assert_not_called()

    def test_read_only_mode_blocks_all_writes_at_transport_boundary(self):
        client = amo.Client()
        with self.assertRaises(amo.AMOError):
            client.request(amo.UPLOAD, method="POST")
        with self.assertRaises(amo.AMOError):
            client.request(amo.ADDON, method="PUT")
        self.https.assert_not_called()


if __name__ == "__main__":
    unittest.main(verbosity=2)
