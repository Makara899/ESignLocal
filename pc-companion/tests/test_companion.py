import io
import json
import plistlib
import sys
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from companion import (
    CompanionStateStore,
    TrackedIPA,
    make_companion_handler,
    parse_multipart_form,
    validate_pairing_plist,
)


def invoke_handler(handler_cls, method: str, path: str, body: bytes = b"", headers: dict | None = None):
    headers = headers or {}
    raw_headers = "".join(f"{k}: {v}\r\n" for k, v in headers.items())
    raw_request = f"{method} {path} HTTP/1.1\r\nHost: localhost\r\n{raw_headers}\r\n".encode("utf-8") + body

    class _FakeSocket:
        def __init__(self, data: bytes) -> None:
            self._rfile = io.BytesIO(data)
            self._wfile = io.BytesIO()

        def makefile(self, mode: str, *args, **kwargs):
            return self._rfile if "r" in mode else self._wfile

        def sendall(self, data: bytes) -> None:
            self._wfile.write(data)

    sock = _FakeSocket(raw_request)
    handler_cls(sock, ("127.0.0.1", 12345), None)
    raw_resp = sock._wfile.getvalue()
    head, _, resp_body = raw_resp.partition(b"\r\n\r\n")
    status_line = head.split(b"\r\n", 1)[0].decode("utf-8")
    status_code = int(status_line.split(" ")[1])
    return status_code, resp_body


class CompanionTests(unittest.TestCase):
    def test_parse_multipart_form(self):
        boundary = "Boundary-Test123"
        body = (
            f"--{boundary}\r\n"
            f'Content-Disposition: form-data; name="bundle_id"\r\n\r\n'
            f"com.example.demo\r\n"
            f"--{boundary}\r\n"
            f'Content-Disposition: form-data; name="ipa"; filename="demo.ipa"\r\n'
            f"Content-Type: application/octet-stream\r\n\r\n"
        ).encode("utf-8") + b"PK\x03\x04FAKEIPA" + f"\r\n--{boundary}--\r\n".encode("utf-8")

        fields = parse_multipart_form(body, f"multipart/form-data; boundary={boundary}")
        self.assertEqual(fields["bundle_id"][1], b"com.example.demo")
        self.assertEqual(fields["ipa"][0], "demo.ipa")
        self.assertEqual(fields["ipa"][1], b"PK\x03\x04FAKEIPA")

    def test_tracked_ipa_expiry_threshold(self):
        now = datetime(2026, 12, 1, 12, 0, tzinfo=timezone.utc)
        soon = TrackedIPA(
            bundle_id="com.test.app",
            ipa_path="a.ipa",
            installed_at=(now - timedelta(days=5, hours=12)).isoformat(),
            expires_at=(now + timedelta(hours=36)).isoformat(),
        )
        later = TrackedIPA(
            bundle_id="com.test.app2",
            ipa_path="b.ipa",
            installed_at=now.isoformat(),
            expires_at=(now + timedelta(days=6)).isoformat(),
        )
        self.assertTrue(soon.is_due_for_refresh(threshold_hours=48, now=now))
        self.assertFalse(later.is_due_for_refresh(threshold_hours=48, now=now))

    def test_validate_pairing_plist(self):
        valid = plistlib.dumps({"HostID": "ABC", "DeviceCertificate": b"cert"})
        parsed = validate_pairing_plist(valid)
        self.assertEqual(parsed["HostID"], "ABC")

        invalid = plistlib.dumps({"Foo": "Bar"})
        with self.assertRaises(ValueError):
            validate_pairing_plist(invalid)

    def test_http_health_and_install_endpoints(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            store = CompanionStateStore(Path(tmpdir))
            installed_calls = []

            def fake_installer(ipa_path: Path, udid):
                installed_calls.append((ipa_path.exists(), ipa_path.read_bytes()))
                return "Mock installed OK"

            def fake_lister():
                return [{"serial": "00008110-MOCK", "connection_type": "Network"}]

            handler_cls = make_companion_handler(store, fake_installer, fake_lister)

            status, health_raw = invoke_handler(handler_cls, "GET", "/api/health")
            self.assertEqual(status, 200)
            health_json = json.loads(health_raw.decode("utf-8"))
            self.assertEqual(health_json["devices"][0]["serial"], "00008110-MOCK")

            boundary = "Boundary-HTTP"
            payload = (
                f"--{boundary}\r\n"
                f'Content-Disposition: form-data; name="bundle_id"\r\n\r\n'
                f"com.demo.esign\r\n"
                f"--{boundary}\r\n"
                f'Content-Disposition: form-data; name="ipa"; filename="app.ipa"\r\n\r\n'
            ).encode("utf-8") + b"ZIPDATA" + f"\r\n--{boundary}--\r\n".encode("utf-8")

            post_status, post_raw = invoke_handler(
                handler_cls,
                "POST",
                "/api/install",
                body=payload,
                headers={
                    "Content-Type": f"multipart/form-data; boundary={boundary}",
                    "Content-Length": str(len(payload)),
                },
            )
            self.assertEqual(post_status, 200)
            post_json = json.loads(post_raw.decode("utf-8"))
            self.assertEqual(post_json["message"], "Mock installed OK")
            self.assertEqual(len(installed_calls), 1)
            self.assertEqual(installed_calls[0], (True, b"ZIPDATA"))
            self.assertEqual(len(store.load_all()), 1)


if __name__ == "__main__":
    unittest.main()
