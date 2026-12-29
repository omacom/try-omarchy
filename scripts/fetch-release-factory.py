#!/usr/bin/env python3
"""Fetch and verify a published Try Omarchy release's factory image (and optional app)."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request


DEFAULT_REPO = "omacom/try-omarchy"
REPO_PATTERN = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
TAG_PATTERN = re.compile(r"^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$")
PART_PATTERN = re.compile(r"^omarchy-aarch64-edge\.img\.zst\.(\d{3})$")
SHA256_PATTERN = re.compile(r"^[0-9a-f]{64}$")
CHUNK_BYTES = 1024 * 1024
DOWNLOAD_ATTEMPTS = 3


class FetchError(RuntimeError):
    pass


def validate_repo(repo: str) -> str:
    if not REPO_PATTERN.fullmatch(repo):
        raise FetchError(f"invalid repository: {repo!r}")
    return repo


def validate_tag(tag: str) -> str:
    if not TAG_PATTERN.fullmatch(tag):
        raise FetchError(f"release tag must be vX.Y.Z, got {tag!r}")
    return tag


def parse_api_digest(asset: dict) -> str | None:
    digest = asset.get("digest")
    if not digest:
        return None
    if not isinstance(digest, str) or not digest.startswith("sha256:"):
        raise FetchError(f"unsupported digest on {asset.get('name')}: {digest!r}")
    value = digest.removeprefix("sha256:").lower()
    if not SHA256_PATTERN.fullmatch(value):
        raise FetchError(f"invalid sha256 digest on {asset.get('name')}: {digest!r}")
    return value


def validate_download_url(url: str, repo: str, allowed_hosts: set[str] | None = None) -> str:
    parsed = urllib.parse.urlparse(url)
    hosts = allowed_hosts or {"github.com"}
    if parsed.scheme != "https" or parsed.netloc not in hosts:
        if not (allowed_hosts and parsed.scheme == "http" and parsed.netloc in hosts):
            raise FetchError(f"refusing asset URL outside {sorted(hosts)}: {url}")
    if parsed.netloc == "github.com":
        prefix = f"/{repo}/releases/download/"
        if not parsed.path.startswith(prefix):
            raise FetchError(f"asset URL does not belong to {repo}: {url}")
    return url


def request_headers(for_api: bool) -> dict[str, str]:
    headers = {"User-Agent": "try-omarchy-upgrade-test"}
    if for_api:
        headers["Accept"] = "application/vnd.github+json"
        token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
        if token:
            headers["Authorization"] = f"Bearer {token}"
    return headers


def fetch_release_metadata(repo: str, tag: str | None, api_base: str = "https://api.github.com") -> dict:
    validate_repo(repo)
    if tag:
        validate_tag(tag)
        url = f"{api_base.rstrip('/')}/repos/{repo}/releases/tags/{tag}"
    else:
        url = f"{api_base.rstrip('/')}/repos/{repo}/releases/latest"
    req = urllib.request.Request(url, headers=request_headers(for_api=True))
    try:
        with urllib.request.urlopen(req, timeout=30) as response:
            payload = json.loads(response.read().decode("utf-8"))
    except (urllib.error.URLError, TimeoutError, json.JSONDecodeError, UnicodeDecodeError) as error:
        raise FetchError(f"could not query release metadata from {url}: {error}") from error
    if not isinstance(payload, dict):
        raise FetchError("unexpected release metadata payload")
    if payload.get("draft"):
        raise FetchError(f"refusing draft release {payload.get('tag_name') or payload.get('name')}")
    resolved_tag = payload.get("tag_name", "")
    validate_tag(resolved_tag)
    if tag and resolved_tag != tag:
        raise FetchError(f"expected tag {tag}, got {resolved_tag}")
    return payload


def select_factory_parts(release: dict, repo: str, allowed_hosts: set[str] | None = None) -> list[dict]:
    parts: list[tuple[int, dict]] = []
    for asset in release.get("assets") or []:
        name = asset.get("name", "")
        match = PART_PATTERN.fullmatch(name)
        if not match:
            continue
        index = int(match.group(1))
        url = validate_download_url(asset.get("browser_download_url", ""), repo, allowed_hosts)
        size = asset.get("size")
        if not isinstance(size, int) or size <= 0:
            raise FetchError(f"invalid size for {name}: {size!r}")
        parts.append((index, {
            "name": name,
            "url": url,
            "size": size,
            "sha256": parse_api_digest(asset),
        }))
    parts.sort(key=lambda item: item[0])
    if not parts:
        raise FetchError(f"release {release.get('tag_name')} has no split factory image assets")
    expected = list(range(1, len(parts) + 1))
    actual = [index for index, _ in parts]
    if actual != expected:
        raise FetchError(f"factory parts are not contiguous starting at 001: {actual}")
    return [part for _, part in parts]


def find_asset(release: dict, name: str, repo: str, allowed_hosts: set[str] | None = None) -> dict:
    for asset in release.get("assets") or []:
        if asset.get("name") == name:
            url = validate_download_url(asset.get("browser_download_url", ""), repo, allowed_hosts)
            size = asset.get("size")
            if not isinstance(size, int) or size <= 0:
                raise FetchError(f"invalid size for {name}: {size!r}")
            return {
                "name": name,
                "url": url,
                "size": size,
                "sha256": parse_api_digest(asset),
            }
    raise FetchError(f"release {release.get('tag_name')} is missing asset {name}")


def download_file(url: str, destination: Path, expected_size: int | None, expected_sha256: str | None) -> tuple[int, str]:
    last_error: Exception | None = None
    for attempt in range(1, DOWNLOAD_ATTEMPTS + 1):
        try:
            req = urllib.request.Request(url, headers=request_headers(for_api=False))
            digest = hashlib.sha256()
            written = 0
            with urllib.request.urlopen(req, timeout=120) as response, destination.open("wb") as stream:
                while True:
                    chunk = response.read(CHUNK_BYTES)
                    if not chunk:
                        break
                    stream.write(chunk)
                    digest.update(chunk)
                    written += len(chunk)
            actual_sha = digest.hexdigest()
            if expected_size is not None and written != expected_size:
                raise FetchError(f"{destination.name}: expected {expected_size} bytes, got {written}")
            if expected_sha256 and actual_sha != expected_sha256:
                raise FetchError(f"{destination.name}: sha256 mismatch (expected {expected_sha256}, got {actual_sha})")
            return written, actual_sha
        except (urllib.error.URLError, TimeoutError, OSError, FetchError) as error:
            last_error = error
            destination.unlink(missing_ok=True)
            if isinstance(error, FetchError) and "mismatch" in str(error):
                raise
            if attempt < DOWNLOAD_ATTEMPTS:
                time.sleep(attempt * 2)
    raise FetchError(f"failed to download {url}: {last_error}")


def parse_dmg_digest(text: str) -> str:
    tokens = text.strip().split()
    if len(tokens) < 2 or tokens[1] != "TryOmarchy.dmg" or not SHA256_PATTERN.fullmatch(tokens[0].lower()):
        raise FetchError(f"unexpected TryOmarchy.dmg.sha256 contents: {text!r}")
    return tokens[0].lower()


def extract_app_from_dmg(dmg_path: Path, target_app: Path, factory_dir: Path) -> tuple[dict, dict]:
    if sys.platform != "darwin":
        raise FetchError("--with-app requires macOS (hdiutil)")
    mount_dir = Path(tempfile.mkdtemp(prefix="omarchy-release-dmg-", dir="/private/tmp"))
    attached = False
    try:
        subprocess.run(
            ["hdiutil", "attach", "-nobrowse", "-noautoopen", "-readonly", "-mountpoint", str(mount_dir), str(dmg_path)],
            check=True, stdout=subprocess.DEVNULL,
        )
        attached = True
        mounted_app = mount_dir / "Try Omarchy.app"
        if not mounted_app.is_dir():
            raise FetchError(f"Try Omarchy.app not found inside {dmg_path.name}")
        staging = target_app.parent / f".{target_app.name}.staging-{os.getpid()}"
        if staging.exists():
            shutil.rmtree(staging)
        subprocess.run(["ditto", str(mounted_app), str(staging)], check=True)
        if target_app.exists():
            shutil.rmtree(target_app)
        staging.rename(target_app)

        guest_dir = target_app / "Contents/Resources/guest"
        factory_json_path = guest_dir / "factory.json"
        download_json_path = guest_dir / "download.json"
        if not factory_json_path.is_file() or not download_json_path.is_file():
            raise FetchError("extracted release app is missing factory.json or download.json")
        factory_meta = json.loads(factory_json_path.read_text(encoding="utf-8"))
        download_meta = json.loads(download_json_path.read_text(encoding="utf-8"))
        factory_dir.mkdir(parents=True, exist_ok=True)
        shutil.copy2(factory_json_path, factory_dir / "factory.json")
        shutil.copy2(download_json_path, factory_dir / "download.json")
        return factory_meta, download_meta
    finally:
        if attached:
            subprocess.run(["hdiutil", "detach", "-force", str(mount_dir)], check=False, stdout=subprocess.DEVNULL)
        shutil.rmtree(mount_dir, ignore_errors=True)


def check_cached_release(tag_dir: Path, with_app: bool) -> dict | None:
    marker_path = tag_dir / "release.json"
    if not marker_path.is_file():
        return None
    try:
        marker = json.loads(marker_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return None
    raw_compressed = marker.get("compressed_path")
    if not isinstance(raw_compressed, str) or not raw_compressed:
        return None
    compressed = Path(raw_compressed)
    if not compressed.is_file() or compressed.stat().st_size != marker.get("compressed_bytes"):
        return None
    if with_app:
        raw_app = marker.get("app_path")
        if not isinstance(raw_app, str) or not raw_app:
            return None
        app_path = Path(raw_app)
        factory_json = compressed.parent / "factory.json"
        if not app_path.is_dir() or not factory_json.is_file():
            return None
    return marker


def verify_zstd_integrity(compressed: Path) -> None:
    zstd = shutil.which("zstd")
    if not zstd:
        return
    result = subprocess.run([zstd, "-t", "-q", str(compressed)], capture_output=True, text=True)
    if result.returncode != 0:
        raise FetchError(f"compressed factory image failed zstd integrity check: {result.stderr.strip()}")


def fetch_release(
    repo: str,
    tag: str | None,
    output: Path,
    with_app: bool = False,
    api_base: str = "https://api.github.com",
    allowed_hosts: set[str] | None = None,
) -> dict:
    release = fetch_release_metadata(repo, tag, api_base=api_base)
    resolved_tag = release["tag_name"]
    tag_dir = (output / resolved_tag).resolve()
    cached = check_cached_release(tag_dir, with_app=with_app)
    if cached is not None:
        return cached

    parts = select_factory_parts(release, repo, allowed_hosts=allowed_hosts)
    tag_dir.mkdir(parents=True, exist_ok=True)
    factory_dir = tag_dir / "factory"
    factory_dir.mkdir(parents=True, exist_ok=True)

    app_path: Path | None = None
    factory_meta: dict | None = None
    manifest_parts: dict[str, dict] = {}
    if with_app:
        dmg_asset = find_asset(release, "TryOmarchy.dmg", repo, allowed_hosts=allowed_hosts)
        sha_asset = find_asset(release, "TryOmarchy.dmg.sha256", repo, allowed_hosts=allowed_hosts)
        with tempfile.TemporaryDirectory(prefix="omarchy-dmg-fetch-", dir="/private/tmp") as tmp:
            tmp_dir = Path(tmp)
            sha_file = tmp_dir / "TryOmarchy.dmg.sha256"
            download_file(sha_asset["url"], sha_file, sha_asset["size"], sha_asset["sha256"])
            expected_dmg_sha = parse_dmg_digest(sha_file.read_text(encoding="utf-8"))
            if dmg_asset["sha256"] and dmg_asset["sha256"] != expected_dmg_sha:
                raise FetchError("TryOmarchy.dmg digest disagrees between GitHub API and TryOmarchy.dmg.sha256")
            dmg_file = tmp_dir / "TryOmarchy.dmg"
            print(f"[fetch-release] Downloading {resolved_tag} TryOmarchy.dmg", file=sys.stderr, flush=True)
            download_file(dmg_asset["url"], dmg_file, dmg_asset["size"], expected_dmg_sha)
            app_path = tag_dir / "Try Omarchy.app"
            factory_meta, download_meta = extract_app_from_dmg(dmg_file, app_path, factory_dir)
            for item in download_meta.get("parts") or []:
                name = Path(urllib.parse.urlparse(item["url"]).path).name
                manifest_parts[name] = item

    compressed_path = factory_dir / "omarchy-aarch64-edge.img.zst"
    compressed_sha = ""
    compressed_bytes = 0
    if compressed_path.is_file():
        existing_meta = check_cached_release(tag_dir, with_app=False)
        if existing_meta is not None:
            compressed_sha = existing_meta["compressed_sha256"]
            compressed_bytes = existing_meta["compressed_bytes"]
            if factory_meta and factory_meta.get("compressed", {}).get("sha256") != compressed_sha:
                compressed_sha = ""

    if not compressed_sha:
        partial = factory_dir / f".omarchy-aarch64-edge.img.zst.partial-{os.getpid()}"
        part_tmp = factory_dir / f".part.tmp-{os.getpid()}"
        combined_digest = hashlib.sha256()
        total_bytes = 0
        try:
            with partial.open("wb") as out_stream:
                for part in parts:
                    expected_sha = part["sha256"]
                    expected_size = part["size"]
                    if part["name"] in manifest_parts:
                        m_part = manifest_parts[part["name"]]
                        m_sha = m_part.get("sha256", "").lower()
                        m_size = m_part.get("bytes")
                        if expected_sha and m_sha and expected_sha != m_sha:
                            raise FetchError(f"{part['name']}: GitHub digest disagrees with download.json")
                        expected_sha = expected_sha or m_sha
                        if m_size is not None and m_size != expected_size:
                            raise FetchError(f"{part['name']}: GitHub size disagrees with download.json")
                    if not expected_sha:
                        raise FetchError(f"{part['name']}: no SHA-256 digest available for verification")
                    print(f"[fetch-release] Downloading {resolved_tag} {part['name']}", file=sys.stderr, flush=True)
                    download_file(part["url"], part_tmp, expected_size, expected_sha)
                    with part_tmp.open("rb") as in_stream:
                        while True:
                            chunk = in_stream.read(CHUNK_BYTES)
                            if not chunk:
                                break
                            out_stream.write(chunk)
                            combined_digest.update(chunk)
                            total_bytes += len(chunk)
                    part_tmp.unlink(missing_ok=True)
            compressed_sha = combined_digest.hexdigest()
            compressed_bytes = total_bytes
            if factory_meta:
                expected_compressed = factory_meta.get("compressed", {}).get("sha256", "").lower()
                if expected_compressed and compressed_sha != expected_compressed:
                    raise FetchError(
                        f"assembled factory sha256 mismatch: expected {expected_compressed}, got {compressed_sha}"
                    )
            verify_zstd_integrity(partial)
            partial.rename(compressed_path)
        finally:
            part_tmp.unlink(missing_ok=True)
            partial.unlink(missing_ok=True)

    result = {
        "repo": repo,
        "tag": resolved_tag,
        "compressed_path": str(compressed_path),
        "compressed_sha256": compressed_sha,
        "compressed_bytes": compressed_bytes,
    }
    if app_path is not None:
        result["app_path"] = str(app_path)
    if factory_meta is not None:
        result["factory_omarchy"] = factory_meta.get("omarchy")
        result["factory_kernel"] = factory_meta.get("kernel")

    marker_tmp = tag_dir / f".release.json.tmp-{os.getpid()}"
    marker_tmp.write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    marker_tmp.rename(tag_dir / "release.json")
    return result


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", default=DEFAULT_REPO)
    parser.add_argument("--tag", default=None, help="Published release tag (default: latest release)")
    parser.add_argument("--output", type=Path, default=None, help="Cache directory for downloaded release files")
    parser.add_argument("--with-app", action="store_true", help="Also fetch and extract Try Omarchy.app (macOS)")
    parser.add_argument("--resolve-only", action="store_true", help="Resolve the release tag without downloading assets")
    parser.add_argument("--print-json", action="store_true", help="Print release metadata JSON to stdout")
    args = parser.parse_args()

    if args.resolve_only:
        release = fetch_release_metadata(args.repo, args.tag)
        parts = select_factory_parts(release, args.repo)
        summary = {"repo": args.repo, "tag": release["tag_name"], "parts": len(parts)}
        if args.print_json:
            print(json.dumps(summary))
        else:
            print(release["tag_name"])
        return

    if args.output is None:
        raise FetchError("--output is required unless --resolve-only is set")

    result = fetch_release(args.repo, args.tag, args.output, with_app=args.with_app)
    if args.print_json:
        print(json.dumps(result))
    else:
        print(result["compressed_path"])


if __name__ == "__main__":
    try:
        main()
    except (FetchError, subprocess.CalledProcessError, OSError) as error:
        print(f"fetch-release-factory: {error}", file=sys.stderr)
        raise SystemExit(1)
