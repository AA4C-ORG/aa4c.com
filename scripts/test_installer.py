#!/usr/bin/env python3
"""Comprehensive isolated test suite for static/install.sh (no GitHub / no internet access).

Validates all acceptance criteria:
- Zero GitHub access (external traffic hard-blocked via blackhole proxy, only loopback mirror allowed)
- OpenSSH Ed25519 signature verification (manifest + channel pointer)
- Interrupted download + HTTP 206 Range resume + Content-Range check
- Fallback from failing primary origin to healthy backup origin
- Origin returning HTTP 200 instead of 206 (rewrite from byte 0, never append corruption)
- Tampered archive (exit 22 checksum_mismatch), tampered signature (exit 21 signature_invalid),
  expired manifest (exit 23 manifest_expired)
- Unsupported platform & Linux musl/Alpine rejection (exit 12 unsupported_platform)
- Offline install from bundle archive (signed manifest & standalone --sha256 modes)
- Already-installed idempotency (exit 0), conflict protection (exit 14),
  --upgrade atomic replacement & rollback on post-upgrade failure (exit 25)
- --dry-run zero-write preflight and strict single-JSON stdout contract
"""
from __future__ import annotations

import hashlib
from http.server import BaseHTTPRequestHandler, HTTPServer
import io
import json
import os
from pathlib import Path
import platform
import re
import socket
import subprocess
import tarfile
import tempfile
import threading
import time
import unittest

REPO_ROOT = Path(__file__).resolve().parent.parent
INSTALL_SH = REPO_ROOT / "static/install.sh"
COMMIT_SHA = "b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3"


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def current_unix_target() -> str:
    sys_name = platform.system()
    mach = platform.machine()
    if sys_name == "Darwin" and mach == "arm64":
        return "aarch64-apple-darwin"
    if sys_name == "Linux" and mach == "x86_64":
        return "x86_64-unknown-linux-gnu"
    raise unittest.SkipTest(f"Unsupported host for Unix installer runtime test: {sys_name}/{mach}")


def make_fake_aa4c_script(version: str = "0.0.8", fail_doctor: bool = False) -> bytes:
    doctor_body = "exit 1" if fail_doctor else 'printf \'{"status":"ok","running":false}\n\'; exit 0'
    script = (
        "#!/bin/sh\n"
        'case "$1" in\n'
        f'  version) printf \'{{"version":"{version}","commit":"{COMMIT_SHA}"}}\\n\'; exit 0 ;;\n'
        '  commands) printf \'[{"id":"devices.list","tier":"read"}]\\n\'; exit 0 ;;\n'
        f"  doctor) {doctor_body} ;;\n"
        "  *) exit 2 ;;\n"
        "esac\n"
    )
    # Pad archive payload to >120 KiB so HTTP 206 interrupted-resume tests have realistic byte ranges
    padding = "# " + ("AA4C-PAD-0123456789abcdef" * 160) + "\n"
    return (script + padding * 35).encode("utf-8")


def make_tar_gz_bytes(entries: dict[str, bytes]) -> bytes:
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tf:
        for name, data in entries.items():
            info = tarfile.TarInfo(name=name)
            info.size = len(data)
            info.mode = 0o755 if name.endswith(("aa4c", "aa4c-desktop")) else 0o644
            tf.addfile(info, io.BytesIO(data))
    return buf.getvalue()


def create_test_keypair(td: Path) -> tuple[Path, Path]:
    priv = td / "release_test_ed25519"
    subprocess.run(
        ["ssh-keygen", "-t", "ed25519", "-N", "", "-C", "release@aa4c.com", "-f", str(priv)],
        check=True,
        capture_output=True,
    )
    pub_parts = (td / "release_test_ed25519.pub").read_text(encoding="utf-8").strip().split()
    allowed = td / "allowed_signers"
    allowed.write_text(
        f'release@aa4c.com namespaces="aa4c-release-manifest,aa4c-release-channel,aa4c-installer" '
        f"{pub_parts[0]} {pub_parts[1]}\n",
        encoding="utf-8",
    )
    return priv, allowed


def sign_bytes(priv_key: Path, namespace: str, payload: bytes, td: Path, label: str) -> bytes:
    f = td / f"sign_{label}"
    f.write_bytes(payload)
    sig_f = Path(str(f) + ".sig")
    if sig_f.exists():
        sig_f.unlink()
    subprocess.run(
        ["ssh-keygen", "-Y", "sign", "-f", str(priv_key), "-n", namespace, str(f)],
        check=True,
        capture_output=True,
    )
    return sig_f.read_bytes()


def build_signed_fixture(
    td: Path,
    priv: Path,
    target: str,
    tag: str = "v0.0.8",
    channel: str = "preview",
    bin_bytes: bytes | None = None,
    expires_offset_secs: int = 86400 * 180,
) -> dict[str, bytes]:
    if bin_bytes is None:
        bin_bytes = make_fake_aa4c_script(version=tag.lstrip("v"))
    desktop_bytes = b"#!/bin/sh\necho desktop\n"
    cli_prefix = f"aa4c-cli-{tag}-{target}"
    bundle_prefix = f"aa4c-{tag}-{target}"
    cli_name = f"{cli_prefix}.tar.gz"
    bundle_name = f"{bundle_prefix}.tar.gz"

    cli_tar = make_tar_gz_bytes(
        {
            f"{cli_prefix}/aa4c": bin_bytes,
            f"{cli_prefix}/LICENSE": b"Apache-2.0 OR MIT\n",
        }
    )
    bundle_tar = make_tar_gz_bytes(
        {
            f"{bundle_prefix}/aa4c": bin_bytes,
            f"{bundle_prefix}/aa4c-desktop": desktop_bytes,
            f"{bundle_prefix}/LICENSE": b"Apache-2.0 OR MIT\n",
        }
    )

    now = int(time.time())
    exp = now + expires_offset_secs
    manifest = {
        "schema_version": 2,
        "product": "AA4C",
        "tag": tag,
        "version": tag.lstrip("v"),
        "channel": channel,
        "commit": COMMIT_SHA,
        "published_at": "2026-12-31T08:00:00Z",
        "published_epoch": now,
        "expires_at": "2027-06-29T08:00:00Z",
        "expires_epoch": exp,
        "signer_identity": "release@aa4c.com",
        "signature_namespace": "aa4c-release-manifest",
        "key_id": "SHA256:test",
        "targets": [
            {
                "target": target,
                "os": "macOS" if "darwin" in target else "Linux",
                "arch": "Apple Silicon" if "aarch64" in target else "x86_64",
                "abi": "darwin" if "darwin" in target else "gnu",
                "cli": {
                    "name": cli_name,
                    "size": len(cli_tar),
                    "sha256": sha256_bytes(cli_tar),
                    "archive_format": "tar.gz",
                    "binary_path": f"{cli_prefix}/aa4c",
                    "binary_sha256": sha256_bytes(bin_bytes),
                },
                "bundle": {
                    "name": bundle_name,
                    "size": len(bundle_tar),
                    "sha256": sha256_bytes(bundle_tar),
                    "archive_format": "tar.gz",
                    "cli_path": f"{bundle_prefix}/aa4c",
                    "desktop_path": f"{bundle_prefix}/aa4c-desktop",
                    "cli_sha256": sha256_bytes(bin_bytes),
                    "desktop_sha256": sha256_bytes(desktop_bytes),
                },
            }
        ],
    }
    manifest_bytes = (json.dumps(manifest, indent=2) + "\n").encode("utf-8")
    manifest_sig = sign_bytes(priv, "aa4c-release-manifest", manifest_bytes, td, f"manifest_{tag}_{now}")

    chan_doc = {
        "schema_version": 2,
        "product": "AA4C",
        "channel": channel,
        "tag": tag,
        "version": tag.lstrip("v"),
        "commit": COMMIT_SHA,
        "published_epoch": now,
        "expires_epoch": exp,
        "manifest_sha256": sha256_bytes(manifest_bytes),
    }
    chan_bytes = (json.dumps(chan_doc, indent=2) + "\n").encode("utf-8")
    chan_sig = sign_bytes(priv, "aa4c-release-channel", chan_bytes, td, f"chan_{channel}_{now}")

    return {
        f"channels/{channel}.json": chan_bytes,
        f"channels/{channel}.json.sig": chan_sig,
        f"releases/{tag}/manifest.json": manifest_bytes,
        f"releases/{tag}/manifest.json.sig": manifest_sig,
        f"releases/{tag}/{cli_name}": cli_tar,
        f"releases/{tag}/{bundle_name}": bundle_tar,
        "__cli_name__": cli_name.encode(),
        "__bundle_name__": bundle_name.encode(),
        "__bin_sha__": sha256_bytes(bin_bytes).encode(),
    }


class MockCdnServer:
    """Loopback CDN server supporting HTTP 206 resume, fault injection, and 200-ignore-Range simulation."""

    def __init__(self, files: dict[str, bytes]) -> None:
        self.files = {k: v for k, v in files.items() if not k.startswith("__")}
        self.fail_all_503 = False
        self.interrupt_first_n_downloads = 0
        self.fail_503_after_interrupt = False
        self.ignore_range_return_200 = False
        self.requests_log: list[tuple[str, str | None, int]] = []
        self._dl_hits = 0
        parent = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format, *args):  # noqa: A002
                pass

            def do_GET(self):
                key = self.path.lstrip("/")
                rng = self.headers.get("Range")
                if parent.fail_all_503:
                    parent.requests_log.append((key, rng, 503))
                    self.send_response(503)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                if key not in parent.files:
                    parent.requests_log.append((key, rng, 404))
                    self.send_response(404)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                data = parent.files[key]
                total = len(data)
                is_archive = key.endswith(".tar.gz")

                if is_archive and parent.fail_503_after_interrupt and parent._dl_hits >= parent.interrupt_first_n_downloads and parent._dl_hits > 0:
                    parent.requests_log.append((key, rng, 503))
                    self.send_response(503)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return

                if is_archive and parent.interrupt_first_n_downloads > 0 and parent._dl_hits < parent.interrupt_first_n_downloads:
                    parent._dl_hits += 1
                    cut = max(1, total // 3)
                    if rng and rng.startswith("bytes="):
                        start = int(rng.split("=", 1)[1].split("-", 1)[0])
                        end = total - 1
                        partial = data[start : start + cut]
                        parent.requests_log.append((key, rng, 206))
                        self.send_response(206)
                        self.send_header("Accept-Ranges", "bytes")
                        self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
                        self.send_header("Content-Length", str(total - start))
                        self.send_header("Connection", "close")
                        self.end_headers()
                        self.wfile.write(partial)
                        self.wfile.flush()
                        self.close_connection = True
                        return
                    parent.requests_log.append((key, rng, 200))
                    self.send_response(200)
                    self.send_header("Accept-Ranges", "bytes")
                    self.send_header("Content-Length", str(total))
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.wfile.write(data[:cut])
                    self.wfile.flush()
                    self.close_connection = True
                    return

                if rng and rng.startswith("bytes=") and not parent.ignore_range_return_200:
                    m = re.fullmatch(r"bytes=(\d+)-(\d*)", rng.strip())
                    if m:
                        start = int(m.group(1))
                        end = int(m.group(2)) if m.group(2) else total - 1
                        if start >= total or end >= total or start > end:
                            parent.requests_log.append((key, rng, 416))
                            self.send_response(416)
                            self.send_header("Content-Range", f"bytes */{total}")
                            self.send_header("Content-Length", "0")
                            self.end_headers()
                            return
                        chunk = data[start : end + 1]
                        parent.requests_log.append((key, rng, 206))
                        self.send_response(206)
                        self.send_header("Accept-Ranges", "bytes")
                        self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
                        self.send_header("Content-Length", str(len(chunk)))
                        self.end_headers()
                        self.wfile.write(chunk)
                        return

                parent.requests_log.append((key, rng, 200))
                self.send_response(200)
                if not parent.ignore_range_return_200:
                    self.send_header("Accept-Ranges", "bytes")
                self.send_header("Content-Length", str(total))
                self.end_headers()
                self.wfile.write(data)

        self.httpd = HTTPServer(("127.0.0.1", 0), Handler)
        self.base_url = f"http://127.0.0.1:{self.httpd.server_port}"
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()

    def close(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()


def isolated_env(home_dir: Path, extra: dict[str, str] | None = None) -> dict[str, str]:
    """Build an isolated environment where GitHub and all public internet hosts are blackholed."""
    # Find a guaranteed-closed loopback port for blackhole proxy
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.bind(("127.0.0.1", 0))
    dead_port = s.getsockname()[1]
    s.close()

    env = {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME": str(home_dir),
        "TMPDIR": str(home_dir),
        # Hard-block any request to github.com or any non-loopback host
        "HTTP_PROXY": f"http://127.0.0.1:{dead_port}",
        "HTTPS_PROXY": f"http://127.0.0.1:{dead_port}",
        "http_proxy": f"http://127.0.0.1:{dead_port}",
        "https_proxy": f"http://127.0.0.1:{dead_port}",
        "NO_PROXY": "127.0.0.1,localhost",
        "no_proxy": "127.0.0.1,localhost",
    }
    if extra:
        env.update(extra)
    return env


def run_installer(args: list[str], env: dict[str, str]) -> tuple[int, dict, str]:
    proc = subprocess.run(
        ["sh", str(INSTALL_SH), "--json", *args],
        env=env,
        capture_output=True,
        text=True,
    )
    stdout_lines = [ln for ln in proc.stdout.splitlines() if ln.strip()]
    if len(stdout_lines) != 1:
        raise AssertionError(
            f"Expected exactly 1 JSON line on stdout, got {len(stdout_lines)}:\n"
            f"STDOUT={proc.stdout!r}\nSTDERR={proc.stderr!r}"
        )
    parsed = json.loads(stdout_lines[0])
    return proc.returncode, parsed, proc.stderr


class InstallerIsolatedTests(unittest.TestCase):
    def setUp(self) -> None:
        self.target = current_unix_target()
        self.td_obj = tempfile.TemporaryDirectory()
        self.td = Path(self.td_obj.name)
        self.priv, self.allowed = create_test_keypair(self.td)
        self.fixture = build_signed_fixture(self.td, self.priv, self.target)

    def tearDown(self) -> None:
        self.td_obj.cleanup()

    def test_01_isolated_no_github_clean_install_and_zero_side_effects(self) -> None:
        cdn = MockCdnServer(self.fixture)
        try:
            home = self.td / "home_clean"
            home.mkdir()
            dest = home / ".local/bin"
            rc, res, _ = run_installer(
                [
                    "--mirror",
                    cdn.base_url,
                    "--channel",
                    "preview",
                    "--dest",
                    str(dest),
                    "--allowed-signers",
                    str(self.allowed),
                ],
                isolated_env(home),
            )
            self.assertEqual(rc, 0, res)
            self.assertEqual(res["status"], "ok")
            self.assertEqual(res["code"], "ok")
            self.assertEqual(res["version"], "v0.0.8")
            self.assertTrue(res["verified_signature"])
            self.assertFalse(res["already_installed"])
            installed = dest / "aa4c"
            self.assertTrue(installed.is_file())
            self.assertFalse((dest / "aa4c-desktop").exists())
            # Zero side-effects: no state DB, no shell rc edits, no leftover temp dirs
            self.assertEqual([p.name for p in dest.iterdir()], ["aa4c"])
            self.assertFalse(any(home.rglob("state.redb")))
        finally:
            cdn.close()

    def test_02_http_206_resume_after_interrupted_download(self) -> None:
        cdn = MockCdnServer(self.fixture)
        cdn.interrupt_first_n_downloads = 2  # Interrupt initial 200 AND first 206 resume
        try:
            home = self.td / "home_resume"
            home.mkdir()
            dest = home / "bin"
            rc, res, _ = run_installer(
                [
                    "--mirror",
                    cdn.base_url,
                    "--version",
                    "v0.0.8",
                    "--dest",
                    str(dest),
                    "--allowed-signers",
                    str(self.allowed),
                ],
                isolated_env(home),
            )
            self.assertEqual(rc, 0, res)
            range_206_hits = [r for r in cdn.requests_log if r[1] and r[1].startswith("bytes=") and r[2] == 206]
            self.assertGreaterEqual(len(range_206_hits), 2, cdn.requests_log)
            self.assertTrue((dest / "aa4c").is_file())
        finally:
            cdn.close()

    def test_03_fallback_from_failing_primary_to_backup_origin(self) -> None:
        primary = MockCdnServer(self.fixture)
        primary.fail_all_503 = True
        backup = MockCdnServer(self.fixture)
        try:
            home = self.td / "home_fallback"
            home.mkdir()
            dest = home / "bin"
            rc, res, _ = run_installer(
                [
                    "--mirror",
                    primary.base_url,
                    "--mirror",
                    backup.base_url,
                    "--channel",
                    "preview",
                    "--dest",
                    str(dest),
                    "--allowed-signers",
                    str(self.allowed),
                ],
                isolated_env(home),
            )
            self.assertEqual(rc, 0, res)
            self.assertEqual(res["source"], backup.base_url)
            self.assertTrue((dest / "aa4c").is_file())
        finally:
            primary.close()
            backup.close()

    def test_04_backup_without_range_returns_200_rewrites_cleanly(self) -> None:
        primary = MockCdnServer(self.fixture)
        primary.interrupt_first_n_downloads = 1
        primary.fail_503_after_interrupt = True  # Send 1/3 then go 503 so installer fails over with partial file
        backup = MockCdnServer(self.fixture)
        backup.ignore_range_return_200 = True  # Ignores Range and serves full HTTP 200
        try:
            home = self.td / "home_norange"
            home.mkdir()
            dest = home / "bin"
            rc, res, _ = run_installer(
                [
                    "--mirror",
                    primary.base_url,
                    "--mirror",
                    backup.base_url,
                    "--version",
                    "v0.0.8",
                    "--dest",
                    str(dest),
                    "--allowed-signers",
                    str(self.allowed),
                ],
                isolated_env(home),
            )
            self.assertEqual(rc, 0, res)
            backup_archive_hits = [r for r in backup.requests_log if r[0].endswith(".tar.gz")]
            self.assertTrue(any(r[1] and r[2] == 200 for r in backup_archive_hits), backup_archive_hits)
            self.assertTrue((dest / "aa4c").is_file())
        finally:
            primary.close()
            backup.close()

    def test_05_tampered_archive_stops_with_checksum_mismatch_22(self) -> None:
        bad_files = dict(self.fixture)
        cli_key = f"releases/v0.0.8/{self.fixture['__cli_name__'].decode()}"
        bad_files[cli_key] = bad_files[cli_key][:-1] + bytes([bad_files[cli_key][-1] ^ 0xFF])
        cdn = MockCdnServer(bad_files)
        try:
            home = self.td / "home_badsha"
            home.mkdir()
            dest = home / "bin"
            rc, res, _ = run_installer(
                [
                    "--mirror",
                    cdn.base_url,
                    "--version",
                    "v0.0.8",
                    "--dest",
                    str(dest),
                    "--allowed-signers",
                    str(self.allowed),
                ],
                isolated_env(home),
            )
            self.assertEqual(rc, 22, res)
            self.assertEqual(res["code"], "checksum_mismatch")
            self.assertFalse((dest / "aa4c").exists())
        finally:
            cdn.close()

    def test_06_tampered_signature_stops_with_21_distinct_from_network(self) -> None:
        bad_files = dict(self.fixture)
        bad_files["releases/v0.0.8/manifest.json"] = bad_files["releases/v0.0.8/manifest.json"] + b" "
        cdn = MockCdnServer(bad_files)
        try:
            home = self.td / "home_badsig"
            home.mkdir()
            dest = home / "bin"
            rc, res, _ = run_installer(
                [
                    "--mirror",
                    cdn.base_url,
                    "--version",
                    "v0.0.8",
                    "--dest",
                    str(dest),
                    "--allowed-signers",
                    str(self.allowed),
                ],
                isolated_env(home),
            )
            self.assertEqual(rc, 21, res)
            self.assertEqual(res["code"], "signature_invalid")
            self.assertFalse((dest / "aa4c").exists())
        finally:
            cdn.close()

    def test_07_expired_manifest_rejected_with_23_unless_allow_expired(self) -> None:
        expired_fixture = build_signed_fixture(
            self.td, self.priv, self.target, tag="v0.0.8", expires_offset_secs=-3600
        )
        cdn = MockCdnServer(expired_fixture)
        try:
            home = self.td / "home_expired"
            home.mkdir()
            dest = home / "bin"
            rc, res, _ = run_installer(
                [
                    "--mirror",
                    cdn.base_url,
                    "--version",
                    "v0.0.8",
                    "--dest",
                    str(dest),
                    "--allowed-signers",
                    str(self.allowed),
                ],
                isolated_env(home),
            )
            self.assertEqual(rc, 23, res)
            self.assertEqual(res["code"], "manifest_expired")

            rc2, res2, _ = run_installer(
                [
                    "--mirror",
                    cdn.base_url,
                    "--version",
                    "v0.0.8",
                    "--dest",
                    str(dest),
                    "--allowed-signers",
                    str(self.allowed),
                    "--allow-expired",
                ],
                isolated_env(home),
            )
            self.assertEqual(rc2, 0, res2)
        finally:
            cdn.close()

    def test_08_unsupported_arch_and_linux_musl_rejected_with_12(self) -> None:
        home = self.td / "home_plat"
        home.mkdir()
        rc_intel, res_intel, _ = run_installer(
            ["--dry-run"],
            isolated_env(
                home,
                {
                    "AA4C_TEST_PLATFORM_OVERRIDE": "1",
                    "AA4C_TEST_OS": "Darwin",
                    "AA4C_TEST_ARCH": "x86_64",
                },
            ),
        )
        self.assertEqual(rc_intel, 12, res_intel)
        self.assertEqual(res_intel["code"], "unsupported_platform")

        rc_musl, res_musl, _ = run_installer(
            ["--dry-run"],
            isolated_env(
                home,
                {
                    "AA4C_TEST_PLATFORM_OVERRIDE": "1",
                    "AA4C_TEST_OS": "Linux",
                    "AA4C_TEST_ARCH": "x86_64",
                    "AA4C_TEST_ABI": "musl",
                },
            ),
        )
        self.assertEqual(rc_musl, 12, res_musl)
        self.assertEqual(res_musl["code"], "unsupported_platform")

    def test_09_offline_bundle_signed_and_sha256_modes(self) -> None:
        home = self.td / "home_offline"
        home.mkdir()
        bundle_name = self.fixture["__bundle_name__"].decode()
        bundle_path = home / bundle_name
        bundle_bytes = self.fixture[f"releases/v0.0.8/{bundle_name}"]
        bundle_path.write_bytes(bundle_bytes)
        manifest_path = home / "manifest.json"
        manifest_sig_path = home / "manifest.json.sig"
        manifest_path.write_bytes(self.fixture["releases/v0.0.8/manifest.json"])
        manifest_sig_path.write_bytes(self.fixture["releases/v0.0.8/manifest.json.sig"])

        # 9a: signed manifest offline extraction from desktop bundle (installs only CLI)
        dest_a = home / "bin_a"
        rc, res, _ = run_installer(
            [
                "--offline",
                str(bundle_path),
                "--manifest",
                str(manifest_path),
                "--manifest-sig",
                str(manifest_sig_path),
                "--dest",
                str(dest_a),
                "--allowed-signers",
                str(self.allowed),
            ],
            isolated_env(home),
        )
        self.assertEqual(rc, 0, res)
        self.assertEqual(res["source"], "offline")
        self.assertTrue(res["verified_signature"])
        self.assertTrue((dest_a / "aa4c").is_file())
        self.assertFalse((dest_a / "aa4c-desktop").exists())

        # 9b: --sha256 offline mode (compatible with v0.0.7 bundles)
        dest_b = home / "bin_b"
        rc_b, res_b, _ = run_installer(
            [
                "--offline",
                str(bundle_path),
                "--sha256",
                sha256_bytes(bundle_bytes),
                "--dest",
                str(dest_b),
            ],
            isolated_env(home),
        )
        self.assertEqual(rc_b, 0, res_b)
        self.assertTrue((dest_b / "aa4c").is_file())

        # 9c: wrong --sha256 rejected with 22
        dest_c = home / "bin_c"
        rc_c, res_c, _ = run_installer(
            [
                "--offline",
                str(bundle_path),
                "--sha256",
                "0" * 64,
                "--dest",
                str(dest_c),
            ],
            isolated_env(home),
        )
        self.assertEqual(rc_c, 22, res_c)
        self.assertFalse((dest_c / "aa4c").exists())

    def test_10_existing_idempotent_conflict_upgrade_and_rollback(self) -> None:
        cdn = MockCdnServer(self.fixture)
        try:
            home = self.td / "home_upgrade"
            home.mkdir()
            dest = home / "bin"
            # Initial install
            rc, res, _ = run_installer(
                ["--mirror", cdn.base_url, "--version", "v0.0.8", "--dest", str(dest), "--allowed-signers", str(self.allowed)],
                isolated_env(home),
            )
            self.assertEqual(rc, 0, res)

            # 10a: Re-running same version is idempotent (exit 0, already_installed=true)
            rc_same, res_same, _ = run_installer(
                ["--mirror", cdn.base_url, "--version", "v0.0.8", "--dest", str(dest), "--allowed-signers", str(self.allowed)],
                isolated_env(home),
            )
            self.assertEqual(rc_same, 0, res_same)
            self.assertEqual(res_same["code"], "already_installed")
            self.assertTrue(res_same["already_installed"])

            # 10b: Existing different binary without --upgrade must stop with exit 14 and preserve old binary
            old_content = b"#!/bin/sh\necho OLD_USER_BINARY\n"
            (dest / "aa4c").write_bytes(old_content)
            (dest / "aa4c").chmod(0o755)
            rc_conf, res_conf, _ = run_installer(
                ["--mirror", cdn.base_url, "--version", "v0.0.8", "--dest", str(dest), "--allowed-signers", str(self.allowed)],
                isolated_env(home),
            )
            self.assertEqual(rc_conf, 14, res_conf)
            self.assertEqual(res_conf["code"], "already_installed_conflict")
            self.assertEqual((dest / "aa4c").read_bytes(), old_content)

            # 10c: --upgrade with broken post-install doctor check must rollback to old binary
            broken_fixture = build_signed_fixture(
                self.td,
                self.priv,
                self.target,
                tag="v0.0.9",
                bin_bytes=make_fake_aa4c_script(version="0.0.9", fail_doctor=True),
            )
            broken_cdn = MockCdnServer(broken_fixture)
            try:
                rc_rb, res_rb, _ = run_installer(
                    [
                        "--mirror",
                        broken_cdn.base_url,
                        "--version",
                        "v0.0.9",
                        "--dest",
                        str(dest),
                        "--allowed-signers",
                        str(self.allowed),
                        "--upgrade",
                    ],
                    isolated_env(home),
                )
                self.assertEqual(rc_rb, 25, res_rb)
                self.assertEqual(res_rb["code"], "verify_failed")
                # Old binary MUST be restored byte-for-byte
                self.assertEqual((dest / "aa4c").read_bytes(), old_content)
            finally:
                broken_cdn.close()

            # 10d: --upgrade with healthy binary succeeds cleanly
            rc_up, res_up, _ = run_installer(
                [
                    "--mirror",
                    cdn.base_url,
                    "--version",
                    "v0.0.8",
                    "--dest",
                    str(dest),
                    "--allowed-signers",
                    str(self.allowed),
                    "--upgrade",
                ],
                isolated_env(home),
            )
            self.assertEqual(rc_up, 0, res_up)
            self.assertEqual(sha256_bytes((dest / "aa4c").read_bytes()), self.fixture["__bin_sha__"].decode())
            self.assertEqual([p.name for p in dest.iterdir()], ["aa4c"])
        finally:
            cdn.close()

    def test_11_dry_run_writes_zero_files(self) -> None:
        cdn = MockCdnServer(self.fixture)
        try:
            home = self.td / "home_dry"
            home.mkdir()
            dest = home / "never_created_dir"
            rc, res, _ = run_installer(
                [
                    "--mirror",
                    cdn.base_url,
                    "--channel",
                    "preview",
                    "--dest",
                    str(dest),
                    "--allowed-signers",
                    str(self.allowed),
                    "--dry-run",
                ],
                isolated_env(home),
            )
            self.assertEqual(rc, 0, res)
            self.assertEqual(res["code"], "dry_run_ok")
            self.assertTrue(res["dry_run"])
            self.assertFalse(dest.exists())
        finally:
            cdn.close()

    def test_12_network_unreachable_returns_11_distinct_from_sig_error(self) -> None:
        home = self.td / "home_neterr"
        home.mkdir()
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.bind(("127.0.0.1", 0))
        dead_port = s.getsockname()[1]
        s.close()
        rc, res, _ = run_installer(
            [
                "--mirror",
                f"http://127.0.0.1:{dead_port}",
                "--version",
                "v0.0.8",
                "--dest",
                str(home / "bin"),
                "--allowed-signers",
                str(self.allowed),
            ],
            isolated_env(home),
        )
        self.assertEqual(rc, 11, res)
        self.assertEqual(res["code"], "network_error")

    def test_13_proxy_connect_header_ignored_by_http_parser(self) -> None:
        """HTTP/1.1 200 Connection established from an HTTPS proxy must never be parsed as origin 200."""
        hdr_proxy_only = self.td / "hdr_proxy_only.txt"
        hdr_proxy_only.write_bytes(
            b"HTTP/1.1 200 Connection established\r\n"
            b"Proxy-Agent: test-proxy/1.0\r\n\r\n"
        )
        hdr_proxy_then_206 = self.td / "hdr_proxy_then_206.txt"
        hdr_proxy_then_206.write_bytes(
            b"HTTP/1.1 200 Connection Established\r\n\r\n"
            b"HTTP/1.1 206 Partial Content\r\n"
            b"Content-Range: bytes 1024-2047/2048\r\n\r\n"
        )
        hdr_proxy_then_503 = self.td / "hdr_proxy_then_503.txt"
        hdr_proxy_then_503.write_bytes(
            b"HTTP/1.0 200 connection established\r\n\r\n"
            b"HTTP/2 503\r\n\r\n"
        )
        script = (
            f"awk '/^last_http_status\\(\\)/,/^download_with_resume_one_origin\\(\\)/' {INSTALL_SH} "
            "| sed '$d' > " + str(self.td / "http_helpers.sh") + "\n"
            f'. "{self.td / "http_helpers.sh"}"\n'
            f'printf "ONLY=%s\\n" "$(last_http_status "{hdr_proxy_only}")"\n'
            f'printf "P206=%s\\n" "$(last_http_status "{hdr_proxy_then_206}")"\n'
            f'printf "CR206=%s\\n" "$(last_content_range "{hdr_proxy_then_206}")"\n'
            f'printf "P503=%s\\n" "$(last_http_status "{hdr_proxy_then_503}")"\n'
        )
        proc = subprocess.run(["sh", "-c", script], capture_output=True, text=True, check=True)
        kv = dict(line.split("=", 1) for line in proc.stdout.strip().splitlines())
        self.assertEqual(kv["ONLY"], "")
        self.assertEqual(kv["P206"], "206")
        self.assertEqual(kv["CR206"], "bytes 1024-2047/2048")
        self.assertEqual(kv["P503"], "503")


if __name__ == "__main__":
    unittest.main(verbosity=2)
