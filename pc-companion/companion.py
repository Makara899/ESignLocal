#!/usr/bin/env python3
"""
ESignLocal Windows PC Companion
-------------------------------
1. Generates .mobiledevicepairing files for on-device loopback refresh.
2. Installs .ipa files onto an iPhone over USB or Wi-Fi (via pymobiledevice3).
3. Runs a background Wi-Fi LAN HTTP server & auto-refresh scheduler so ESignLocal
   on your iPhone can install/refresh IPAs wirelessly before 7-day expiry.
"""

from __future__ import annotations

import argparse
import json
import os
import plistlib
import socket
import sys
import tempfile
import threading
import time
from dataclasses import asdict, dataclass
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Callable, Dict, List, Optional, Tuple


DEFAULT_STATE_DIR = Path.home() / ".esignlocal-companion"
REFRESH_INTERVAL_DAYS = 5
EXPIRY_DAYS = 7


@dataclass
class TrackedIPA:
    bundle_id: str
    ipa_path: str
    installed_at: str
    expires_at: str
    last_status: str = "Installed"

    def is_due_for_refresh(self, threshold_hours: int = 48, now: Optional[datetime] = None) -> bool:
        now = now or datetime.now(timezone.utc)
        exp = datetime.fromisoformat(self.expires_at)
        if exp.tzinfo is None:
            exp = exp.replace(tzinfo=timezone.utc)
        return (exp - now) <= timedelta(hours=threshold_hours)


class CompanionStateStore:
    def __init__(self, state_dir: Path = DEFAULT_STATE_DIR) -> None:
        self.state_dir = Path(state_dir)
        self.ipas_dir = self.state_dir / "ipas"
        self.state_file = self.state_dir / "tracked_apps.json"
        self.state_dir.mkdir(parents=True, exist_ok=True)
        self.ipas_dir.mkdir(parents=True, exist_ok=True)
        self._lock = threading.Lock()

    def load_all(self) -> List[TrackedIPA]:
        with self._lock:
            if not self.state_file.exists():
                return []
            raw = json.loads(self.state_file.read_text(encoding="utf-8"))
            return [TrackedIPA(**item) for item in raw]

    def save_all(self, items: List[TrackedIPA]) -> None:
        with self._lock:
            payload = [asdict(item) for item in items]
            self.state_file.write_text(json.dumps(payload, indent=2), encoding="utf-8")

    def upsert_app(self, bundle_id: str, ipa_bytes: bytes, filename: str, status: str = "Installed") -> TrackedIPA:
        safe_name = os.path.basename(filename) or f"{bundle_id}.ipa"
        dest_ipa = self.ipas_dir / f"{bundle_id}_{safe_name}"
        dest_ipa.write_bytes(ipa_bytes)

        now = datetime.now(timezone.utc)
        expires = now + timedelta(days=EXPIRY_DAYS)
        record = TrackedIPA(
            bundle_id=bundle_id,
            ipa_path=str(dest_ipa),
            installed_at=now.isoformat(),
            expires_at=expires.isoformat(),
            last_status=status,
        )

        items = [x for x in self.load_all() if x.bundle_id != bundle_id]
        items.insert(0, record)
        self.save_all(items)
        return record


def parse_multipart_form(body: bytes, content_type: str) -> Dict[str, Tuple[Optional[str], bytes]]:
    """
    Pure-Python multipart/form-data parser compatible with Python 3.13+ (no deprecated cgi module).
    Returns mapping: field_name -> (filename_or_None, raw_bytes).
    """
    if "boundary=" not in content_type:
        raise ValueError("Missing multipart boundary in Content-Type header.")

    boundary_part = content_type.split("boundary=", 1)[1].strip()
    if boundary_part.startswith('"') and boundary_part.endswith('"'):
        boundary_part = boundary_part[1:-1]
    if ";" in boundary_part:
        boundary_part = boundary_part.split(";", 1)[0].strip()

    delimiter = b"--" + boundary_part.encode("utf-8")
    sections = body.split(delimiter)
    fields: Dict[str, Tuple[Optional[str], bytes]] = {}

    for section in sections[1:]:
        if section.startswith(b"--"):
            break
        if section.startswith(b"\r\n"):
            section = section[2:]
        if section.endswith(b"\r\n"):
            section = section[:-2]

        header_end = section.find(b"\r\n\r\n")
        if header_end == -1:
            continue
        header_blob = section[:header_end].decode("utf-8", errors="replace")
        payload = section[header_end + 4 :]

        field_name: Optional[str] = None
        filename: Optional[str] = None
        for line in header_blob.split("\r\n"):
            if line.lower().startswith("content-disposition:"):
                for part in line.split(";"):
                    part = part.strip()
                    if part.startswith("name="):
                        field_name = part.split("=", 1)[1].strip('"')
                    elif part.startswith("filename="):
                        filename = part.split("=", 1)[1].strip('"')
        if field_name:
            fields[field_name] = (filename, payload)

    return fields


def validate_pairing_plist(data: bytes) -> dict:
    parsed = plistlib.loads(data)
    if not isinstance(parsed, dict):
        raise ValueError("Pairing plist root must be a dictionary.")
    if "DeviceCertificate" not in parsed and "HostID" not in parsed:
        raise ValueError("Pairing plist is missing DeviceCertificate / HostID.")
    return parsed


def _require_pymobiledevice3():
    try:
        import pymobiledevice3  # noqa: F401
    except ImportError as exc:
        raise RuntimeError(
            "pymobiledevice3 is not installed. Run: pip install -r requirements.txt"
        ) from exc


def list_connected_devices() -> List[dict]:
    _require_pymobiledevice3()
    from pymobiledevice3.usbmux import list_devices

    devices = list_devices()
    return [
        {
            "serial": d.serial,
            "connection_type": str(d.connection_type),
        }
        for d in devices
    ]


def export_pairing_file(output_path: Path, udid: Optional[str] = None, enable_wifi: bool = True) -> Path:
    _require_pymobiledevice3()
    from pymobiledevice3.lockdown import create_using_usbmux

    lockdown = create_using_usbmux(serial=udid, autopair=True)
    if enable_wifi:
        try:
            lockdown.enable_wifi_connections = True
        except Exception:
            pass

    pair_record = dict(lockdown.pair_record)
    pair_record["UDID"] = lockdown.udid

    output_path = Path(output_path)
    output_path.parent.mkdir(parents=True, exist_ok=True)
    with output_path.open("wb") as fh:
        plistlib.dump(pair_record, fh)
    return output_path


def install_ipa_to_device(ipa_path: Path, udid: Optional[str] = None) -> str:
    _require_pymobiledevice3()
    from pymobiledevice3.lockdown import create_using_usbmux
    from pymobiledevice3.services.installation_proxy import InstallationProxyService

    ipa_path = Path(ipa_path)
    if not ipa_path.exists():
        raise FileNotFoundError(f"IPA not found: {ipa_path}")

    lockdown = create_using_usbmux(serial=udid, autopair=True)
    service = InstallationProxyService(lockdown=lockdown)
    service.install_from_local(str(ipa_path))
    return f"Installed {ipa_path.name} on device {lockdown.udid}"


def make_companion_handler(
    store: CompanionStateStore,
    installer_fn: Callable[[Path, Optional[str]], str],
    device_lister_fn: Callable[[], List[dict]],
):
    class CompanionHTTPHandler(BaseHTTPRequestHandler):
        def log_message(self, format: str, *args) -> None:
            timestamp = datetime.now().strftime("%H:%M:%S")
            sys.stdout.write(f"[{timestamp}] {self.address_string()} - {format % args}\n")

        def _send_json(self, code: int, payload: dict) -> None:
            raw = json.dumps(payload).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def do_GET(self) -> None:
            if self.path == "/api/health":
                try:
                    devices = device_lister_fn()
                except Exception as exc:
                    devices = []
                    self._send_json(200, {"status": "ok", "devices": devices, "warning": str(exc)})
                    return
                self._send_json(200, {"status": "ok", "devices": devices})
                return

            if self.path == "/api/apps":
                apps = [asdict(item) for item in store.load_all()]
                self._send_json(200, {"apps": apps})
                return

            self._send_json(404, {"error": "Not found"})

        def do_POST(self) -> None:
            if self.path != "/api/install":
                self._send_json(404, {"error": "Not found"})
                return

            content_len = int(self.headers.get("Content-Length", "0"))
            if content_len <= 0:
                self._send_json(400, {"error": "Empty request body"})
                return

            body = self.rfile.read(content_len)
            content_type = self.headers.get("Content-Type", "")

            try:
                fields = parse_multipart_form(body, content_type)
                if "ipa" not in fields:
                    self._send_json(400, {"error": "Missing 'ipa' file field"})
                    return

                filename, ipa_bytes = fields["ipa"]
                bundle_id = fields.get("bundle_id", (None, b"unknown.app"))[1].decode("utf-8", errors="replace").strip()

                with tempfile.NamedTemporaryFile(suffix=".ipa", delete=False) as tmp:
                    tmp.write(ipa_bytes)
                    tmp_path = Path(tmp.name)

                try:
                    result_msg = installer_fn(tmp_path, None)
                finally:
                    tmp_path.unlink(missing_ok=True)

                record = store.upsert_app(
                    bundle_id=bundle_id or "unknown.app",
                    ipa_bytes=ipa_bytes,
                    filename=filename or f"{bundle_id}.ipa",
                    status=result_msg,
                )
                self._send_json(200, {"status": "installed", "message": result_msg, "app": asdict(record)})
            except Exception as exc:
                self._send_json(500, {"error": str(exc)})

    return CompanionHTTPHandler


def run_auto_refresh_loop(
    store: CompanionStateStore,
    installer_fn: Callable[[Path, Optional[str]], str],
    stop_event: threading.Event,
    interval_seconds: int = 3600,
) -> None:
    while not stop_event.wait(interval_seconds):
        items = store.load_all()
        changed = False
        for item in items:
            if item.is_due_for_refresh(threshold_hours=48):
                ipa_path = Path(item.ipa_path)
                if ipa_path.exists():
                    try:
                        msg = installer_fn(ipa_path, None)
                        now = datetime.now(timezone.utc)
                        item.installed_at = now.isoformat()
                        item.expires_at = (now + timedelta(days=EXPIRY_DAYS)).isoformat()
                        item.last_status = f"Auto-refreshed: {msg}"
                        changed = True
                    except Exception as exc:
                        item.last_status = f"Auto-refresh pending: {exc}"
                        changed = True
        if changed:
            store.save_all(items)


def get_local_lan_ip() -> str:
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(("8.8.8.8", 80))
            return s.getsockname()[0]
    except Exception:
        return "127.0.0.1"


def main() -> int:
    parser = argparse.ArgumentParser(description="ESignLocal Windows PC Companion")
    sub = parser.add_subparsers(dest="command", required=True)

    pair_cmd = sub.add_parser("pair", help="Pair USB iPhone and export .mobiledevicepairing file")
    pair_cmd.add_argument("-o", "--output", default="device.mobiledevicepairing", help="Output pairing file path")
    pair_cmd.add_argument("--udid", default=None, help="Target device UDID")

    inst_cmd = sub.add_parser("install", help="Install an .ipa onto connected iPhone (USB or Wi-Fi)")
    inst_cmd.add_argument("ipa", help="Path to .ipa file")
    inst_cmd.add_argument("--udid", default=None, help="Target device UDID")

    daemon_cmd = sub.add_parser("daemon", help="Run LAN Wi-Fi installer & auto-refresh daemon")
    daemon_cmd.add_argument("--host", default="0.0.0.0", help="Bind host")
    daemon_cmd.add_argument("--port", type=int, default=8787, help="Bind port")

    sub.add_parser("devices", help="List connected iOS devices")

    args = parser.parse_args()

    if args.command == "devices":
        print(json.dumps(list_connected_devices(), indent=2))
        return 0

    if args.command == "pair":
        out = export_pairing_file(Path(args.output), udid=args.udid)
        print(f"Exported pairing file to: {out.resolve()}")
        print("Transfer this file to your iPhone (Files app / AirDrop / iCloud) and import it in ESignLocal -> Refresh & Auto.")
        return 0

    if args.command == "install":
        msg = install_ipa_to_device(Path(args.ipa), udid=args.udid)
        print(msg)
        return 0

    if args.command == "daemon":
        store = CompanionStateStore()
        handler_cls = make_companion_handler(store, install_ipa_to_device, list_connected_devices)
        server = ThreadingHTTPServer((args.host, args.port), handler_cls)
        stop_event = threading.Event()
        worker = threading.Thread(
            target=run_auto_refresh_loop,
            args=(store, install_ipa_to_device, stop_event),
            daemon=True,
        )
        worker.start()
        lan_ip = get_local_lan_ip()
        print(f"ESignLocal PC Companion running at http://{lan_ip}:{args.port}")
        print(f"Enter http://{lan_ip}:{args.port} in ESignLocal -> Settings -> PC Companion LAN URL")
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            stop_event.set()
            server.shutdown()
        return 0

    return 1


if __name__ == "__main__":
    raise SystemExit(main())
