#!/usr/bin/env python3
"""Unit and contract tests for previous-release upgrade fetching and scripts."""

from __future__ import annotations

import hashlib
from http.server import BaseHTTPRequestHandler, HTTPServer
import importlib.util
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/fetch-release-factory.py"
SPEC = importlib.util.spec_from_file_location("fetch_release_factory", SCRIPT)
assert SPEC and SPEC.loader
fetcher = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(fetcher)


def make_zstd_payload(raw: bytes) -> bytes:
    zstd = shutil.which("zstd")
    if not zstd:
        return raw
    return subprocess.check_output([zstd, "-q", "-c"], input=raw)


class FetchReleaseFactoryTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="fetch-release-test-")
        self.root = Path(self.tmp.name)
        self.payload = make_zstd_payload(b"try-omarchy-factory-fixture-" * 1024)
        mid = len(self.payload) // 2
        self.part1 = self.payload[:mid]
        self.part2 = self.payload[mid:]
        self.requests: list[str] = []
        self.release_override: dict | None = None
        self.corrupt_part2 = False

        test_case = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, format: str, *args: object) -> None:
                return

            def do_GET(self) -> None:
                test_case.requests.append(self.path)
                base = f"http://127.0.0.1:{self.server.server_port}"
                if self.path in ("/repos/omacom/try-omarchy/releases/latest",
                                 "/repos/omacom/try-omarchy/releases/tags/v1.5.0"):
                    body = test_case.release_override or {
                        "tag_name": "v1.5.0",
                        "draft": False,
                        "assets": [
                            {
                                "name": "omarchy-aarch64-edge.img.zst.002",
                                "size": len(test_case.part2),
                                "digest": f"sha256:{hashlib.sha256(test_case.part2).hexdigest()}",
                                "browser_download_url": f"{base}/download/v1.5.0/omarchy-aarch64-edge.img.zst.002",
                            },
                            {
                                "name": "omarchy-aarch64-edge.img.zst.001",
                                "size": len(test_case.part1),
                                "digest": f"sha256:{hashlib.sha256(test_case.part1).hexdigest()}",
                                "browser_download_url": f"{base}/download/v1.5.0/omarchy-aarch64-edge.img.zst.001",
                            },
                        ],
                    }
                    encoded = json.dumps(body).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(encoded)))
                    self.end_headers()
                    self.wfile.write(encoded)
                    return
                if self.path == "/download/v1.5.0/omarchy-aarch64-edge.img.zst.001":
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(test_case.part1)))
                    self.end_headers()
                    self.wfile.write(test_case.part1)
                    return
                if self.path == "/download/v1.5.0/omarchy-aarch64-edge.img.zst.002":
                    data = (b"X" * len(test_case.part2)) if test_case.corrupt_part2 else test_case.part2
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(data)))
                    self.end_headers()
                    self.wfile.write(data)
                    return
                self.send_response(404)
                self.end_headers()

        self.server = HTTPServer(("127.0.0.1", 0), Handler)
        self.api_base = f"http://127.0.0.1:{self.server.server_port}"
        self.host = f"127.0.0.1:{self.server.server_port}"
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def tearDown(self) -> None:
        self.server.shutdown()
        self.server.server_close()
        self.tmp.cleanup()

    def test_fetches_verifies_concatenates_in_order_and_caches(self) -> None:
        out = self.root / "cache"
        first = fetcher.fetch_release(
            "omacom/try-omarchy", None, out, with_app=False,
            api_base=self.api_base, allowed_hosts={self.host},
        )
        self.assertEqual(first["tag"], "v1.5.0")
        compressed = Path(first["compressed_path"])
        self.assertEqual(compressed.read_bytes(), self.payload)
        self.assertEqual(first["compressed_sha256"], hashlib.sha256(self.payload).hexdigest())
        self.assertEqual(first["compressed_bytes"], len(self.payload))

        downloads_before = [p for p in self.requests if p.startswith("/download/")]
        self.assertEqual(len(downloads_before), 2)

        second = fetcher.fetch_release(
            "omacom/try-omarchy", "v1.5.0", out, with_app=False,
            api_base=self.api_base, allowed_hosts={self.host},
        )
        self.assertEqual(second, first)
        downloads_after = [p for p in self.requests if p.startswith("/download/")]
        self.assertEqual(downloads_after, downloads_before)

    def test_rejects_corrupted_part_digest_without_leaving_partial_artifact(self) -> None:
        self.corrupt_part2 = True
        out = self.root / "cache"
        with self.assertRaisesRegex(fetcher.FetchError, "sha256 mismatch"):
            fetcher.fetch_release(
                "omacom/try-omarchy", "v1.5.0", out, with_app=False,
                api_base=self.api_base, allowed_hosts={self.host},
            )
        factory_dir = out / "v1.5.0/factory"
        self.assertFalse((factory_dir / "omarchy-aarch64-edge.img.zst").exists())
        self.assertEqual(list(factory_dir.glob("*")), [])

    def test_rejects_draft_releases(self) -> None:
        self.release_override = {"tag_name": "v1.6.0", "draft": True, "assets": []}
        with self.assertRaisesRegex(fetcher.FetchError, "draft"):
            fetcher.fetch_release_metadata("omacom/try-omarchy", None, api_base=self.api_base)

    def test_rejects_non_contiguous_parts(self) -> None:
        release = {
            "tag_name": "v1.5.0",
            "assets": [
                {
                    "name": "omarchy-aarch64-edge.img.zst.001",
                    "size": 10,
                    "digest": "sha256:" + "0" * 64,
                    "browser_download_url": "https://github.com/omacom/try-omarchy/releases/download/v1.5.0/omarchy-aarch64-edge.img.zst.001",
                },
                {
                    "name": "omarchy-aarch64-edge.img.zst.003",
                    "size": 10,
                    "digest": "sha256:" + "0" * 64,
                    "browser_download_url": "https://github.com/omacom/try-omarchy/releases/download/v1.5.0/omarchy-aarch64-edge.img.zst.003",
                },
            ],
        }
        with self.assertRaisesRegex(fetcher.FetchError, "contiguous"):
            fetcher.select_factory_parts(release, "omacom/try-omarchy")

    def test_rejects_non_github_asset_urls_by_default(self) -> None:
        with self.assertRaisesRegex(fetcher.FetchError, "outside"):
            fetcher.validate_download_url("https://example.invalid/TryOmarchy.dmg", "omacom/try-omarchy")
        with self.assertRaisesRegex(fetcher.FetchError, "does not belong"):
            fetcher.validate_download_url(
                "https://github.com/other/repo/releases/download/v1.5.0/TryOmarchy.dmg",
                "omacom/try-omarchy",
            )

    def test_parse_dmg_digest_validates_format(self) -> None:
        valid = "a" * 64
        self.assertEqual(fetcher.parse_dmg_digest(f"{valid}  TryOmarchy.dmg\n"), valid)
        with self.assertRaises(fetcher.FetchError):
            fetcher.parse_dmg_digest(f"{valid}  other.dmg\n")
        with self.assertRaises(fetcher.FetchError):
            fetcher.parse_dmg_digest("not-a-hash  TryOmarchy.dmg\n")

    def test_cached_release_without_app_path_misses_with_app_even_when_factory_json_exists(self) -> None:
        out = self.root / "cache"
        first = fetcher.fetch_release(
            "omacom/try-omarchy", "v1.5.0", out, with_app=False,
            api_base=self.api_base, allowed_hosts={self.host},
        )
        tag_dir = out / "v1.5.0"
        (Path(first["compressed_path"]).parent / "factory.json").write_text("{}\n", encoding="utf-8")
        self.assertIsNotNone(fetcher.check_cached_release(tag_dir, with_app=False))
        self.assertIsNone(fetcher.check_cached_release(tag_dir, with_app=True))

    def test_upgrade_scripts_parse_and_show_help(self) -> None:
        for script in (ROOT / "guest/tests/desktop/upgrade.sh", ROOT / "tests/e2e/upgrade.sh"):
            self.assertTrue(script.is_file(), script)
            subprocess.run(["bash", "-n", str(script)], check=True)
        result = subprocess.run(["bash", str(ROOT / "tests/e2e/upgrade.sh"), "--help"], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0)
        self.assertIn("--from TAG", result.stdout)
        self.assertIn("--omarchy-update", result.stdout)


if __name__ == "__main__":
    unittest.main()
