#!/usr/bin/env python3
"""只读核对本地发布清单与上游 AA4C-ORG/AA4C GitHub Releases（纯 Python 标准库，零外部依赖、零 Node）。

用法：
  python3 scripts/sync_releases.py --verify-local
  python3 scripts/sync_releases.py --check-upstream [--summary-file "$GITHUB_STEP_SUMMARY"]
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import sys
import urllib.error
import urllib.request

UPSTREAM_REPO = "AA4C-ORG/AA4C"
RELEASES_API = f"https://api.github.com/repos/{UPSTREAM_REPO}/releases?per_page=30"
ALLOWED_SUFFIXES = (
    "-aarch64-apple-darwin.tar.gz",
    "-x86_64-pc-windows-msvc.zip",
    "-x86_64-unknown-linux-gnu.tar.gz",
)
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
COMMIT_RE = re.compile(r"^[0-9a-f]{40}$")


def http_get_bytes(url: str) -> bytes:
    headers = {
        "User-Agent": "aa4c-website-release-verifier/1.0",
        "Accept": "application/vnd.github+json",
    }
    token = os.environ.get("GITHUB_TOKEN", "").strip()
    if token and url.startswith("https://api.github.com/"):
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=20) as resp:
        return resp.read()


def verify_local(repo_root: Path) -> tuple[dict, dict]:
    index_path = repo_root / "static/agents/index.json"
    index = json.loads(index_path.read_text(encoding="utf-8"))
    assert index.get("schema_version") == 1, "unsupported agents/index.json schema_version"
    preview = index.get("preview")
    assert isinstance(preview, dict), "missing preview channel in agents/index.json"
    assert COMMIT_RE.fullmatch(preview.get("commit", "")), "invalid preview commit hash"

    rel_relpath = preview["artifacts"].lstrip("/")
    rel_path = repo_root / "static" / rel_relpath
    release = json.loads(rel_path.read_text(encoding="utf-8"))
    tag = release["tag"]
    assert tag == preview["version"], f"tag mismatch: {tag} vs {preview['version']}"
    assert release["commit"] == preview["commit"], "commit mismatch between index and release"
    assert release["url"] == f"https://github.com/{UPSTREAM_REPO}/releases/tag/{tag}"

    packages = release.get("packages", [])
    assert len(packages) == len(ALLOWED_SUFFIXES), f"expected {len(ALLOWED_SUFFIXES)} platform packages"
    seen_suffixes = set()
    for pkg in packages:
        name = pkg["name"]
        matched = [s for s in ALLOWED_SUFFIXES if name == f"aa4c-{tag}{s}"]
        assert len(matched) == 1, f"unexpected package filename: {name}"
        seen_suffixes.add(matched[0])
        assert pkg["size"] > 0, f"invalid package size: {name}"
        assert SHA256_RE.fullmatch(pkg["sha256"]), f"invalid sha256: {name}"
        assert pkg["digest"] == f"sha256:{pkg['sha256']}", f"digest mismatch: {name}"
        expected_url = f"https://github.com/{UPSTREAM_REPO}/releases/download/{tag}/{name}"
        assert pkg["url"] == expected_url, f"unexpected url: {pkg['url']}"
        assert pkg["checkurl"] == expected_url + ".sha256", f"unexpected checkurl: {pkg['checkurl']}"

    assert seen_suffixes == set(ALLOWED_SUFFIXES), "missing required platform target"

    # v0.0.8+ 可选独立 CLI 包与 dl.aa4c.com 双源校验（向下兼容 v0.0.7）
    cli_packages = release.get("cli_packages")
    if cli_packages is not None:
        assert len(cli_packages) == len(ALLOWED_SUFFIXES), (
            f"expected {len(ALLOWED_SUFFIXES)} standalone CLI packages"
        )
        seen_cli = set()
        for cp in cli_packages:
            cname = cp["name"]
            matched = [s for s in ALLOWED_SUFFIXES if cname == f"aa4c-cli-{tag}{s}"]
            assert len(matched) == 1, f"unexpected standalone CLI package filename: {cname}"
            seen_cli.add(matched[0])
            assert cp["size"] > 0, f"invalid standalone CLI size: {cname}"
            assert SHA256_RE.fullmatch(cp["sha256"]), f"invalid standalone CLI sha256: {cname}"
            assert SHA256_RE.fullmatch(cp["binary_sha256"]), f"invalid binary_sha256: {cname}"
            assert cp["url"] == f"https://dl.aa4c.com/releases/{tag}/{cname}", f"unexpected cli url: {cp['url']}"
            assert (
                cp["github_url"] == f"https://github.com/{UPSTREAM_REPO}/releases/download/{tag}/{cname}"
            ), f"unexpected cli github_url: {cp['github_url']}"
        assert seen_cli == set(ALLOWED_SUFFIXES), "missing required standalone CLI target"

    print(
        f"verify-local: ok ({tag}, {len(packages)} bundles"
        + (f", {len(cli_packages)} standalone CLIs" if cli_packages else "")
        + " verified)"
    )
    return index, release


def parse_sha256_text(raw: bytes, expected_name: str) -> str:
    # 兼容 Windows CRLF 与 UTF-8 BOM
    text = raw.decode("utf-8-sig").replace("\r\n", "\n").strip()
    lines = [line.strip() for line in text.splitlines() if line.strip()]
    assert len(lines) == 1, f"expected 1 checksum line for {expected_name}, got {len(lines)}"
    parts = lines[0].split()
    assert len(parts) >= 2, f"malformed sha256 line for {expected_name}: {lines[0]}"
    digest = parts[0].lower()
    fname = parts[-1].lstrip("*")
    assert SHA256_RE.fullmatch(digest), f"invalid sha256 hex in {expected_name}.sha256"
    assert fname == expected_name, f"checksum filename mismatch: {fname} != {expected_name}"
    return digest


def check_upstream(repo_root: Path, summary_file: str | None) -> int:
    index, local_release = verify_local(repo_root)
    local_tag = local_release["tag"]

    try:
        raw = http_get_bytes(RELEASES_API)
        releases = json.loads(raw.decode("utf-8"))
    except (urllib.error.URLError, TimeoutError, json.JSONDecodeError) as exc:
        warn_lines = [
            "## AA4C 上游发布核对报告（本次未核实）",
            "",
            f"- 官网当前预览通道：`{local_tag}`（commit `{local_release['commit'][:12]}`）",
            "- 核对状态：**本次未核实**（上游 GitHub API 暂不可用，可能触发限流或网络异常）",
            f"- 错误详情：`{exc}`",
            "- 处理策略：继续保留上次已验证的本地发布清单，不自动改写或发布。",
        ]
        emit_summary(warn_lines, summary_file)
        print(
            f"warning: upstream GitHub API unavailable ({exc}); marked unverified and kept local manifest {local_tag}",
            file=sys.stderr,
        )
        return 0

    published = [r for r in releases if not r.get("draft", False)]
    stable = next((r for r in published if not r.get("prerelease", False)), None)
    preview = next((r for r in published if r.get("prerelease", False)), None)

    lines = [
        "## AA4C 上游发布核对报告",
        "",
        f"- 官网当前预览通道：`{local_tag}`（commit `{local_release['commit'][:12]}`）",
        f"- 上游最新正式版：`{stable['tag_name'] if stable else '暂无（stable: null）'}`",
        f"- 上游最新预览版：`{preview['tag_name'] if preview else '暂无'}`",
        "",
    ]

    # 1. 核对当前官网清单中引用的版本在上游是否依然存在且全部资产摘要未漂移。
    upstream_current = next((r for r in published if r.get("tag_name") == local_tag), None)
    if upstream_current is None:
        msg = f"ERROR: local manifest tag {local_tag} was not found or was withdrawn upstream!"
        lines.append(f"> [!CAUTION]\n> {msg}")
        emit_summary(lines, summary_file)
        print(msg, file=sys.stderr)
        return 1

    assets_by_name = {a["name"]: a for a in upstream_current.get("assets", [])}
    for pkg in local_release["packages"]:
        name = pkg["name"]
        asset = assets_by_name.get(name)
        check_asset = assets_by_name.get(name + ".sha256")
        if not asset or not check_asset:
            msg = f"ERROR: missing asset or .sha256 upstream for {name}"
            lines.append(f"> [!CAUTION]\n> {msg}")
            emit_summary(lines, summary_file)
            print(msg, file=sys.stderr)
            return 1
        if asset.get("size") != pkg["size"]:
            msg = f"ERROR: size mismatch for {name}: local={pkg['size']} upstream={asset.get('size')}"
            lines.append(f"> [!CAUTION]\n> {msg}")
            emit_summary(lines, summary_file)
            print(msg, file=sys.stderr)
            return 1
        upstream_digest = asset.get("digest")
        if upstream_digest and upstream_digest != pkg["digest"]:
            msg = f"ERROR: GitHub digest mismatch for {name}: local={pkg['digest']} upstream={upstream_digest}"
            lines.append(f"> [!CAUTION]\n> {msg}")
            emit_summary(lines, summary_file)
            print(msg, file=sys.stderr)
            return 1
        sha_raw = http_get_bytes(check_asset["browser_download_url"])
        parsed_sha = parse_sha256_text(sha_raw, name)
        if parsed_sha != pkg["sha256"]:
            msg = f"ERROR: .sha256 mismatch for {name}: local={pkg['sha256']} upstream={parsed_sha}"
            lines.append(f"> [!CAUTION]\n> {msg}")
            emit_summary(lines, summary_file)
            print(msg, file=sys.stderr)
            return 1

    lines.append(f"- 当前清单 `{local_tag}` 全部 {len(local_release['packages'])} 件资产大小、GitHub digest 与 `.sha256` 校验文本完全一致。")

    # 若当前清单包含 v0.0.8+ 独立 CLI 与 dl.aa4c.com 镜像，同步核对上游独立 CLI 与 CDN 签名清单
    cli_packages = local_release.get("cli_packages")
    if cli_packages:
        for cp in cli_packages:
            cname = cp["name"]
            c_asset = assets_by_name.get(cname)
            c_check = assets_by_name.get(cname + ".sha256")
            if not c_asset or not c_check or c_asset.get("size") != cp["size"]:
                msg = f"ERROR: upstream standalone CLI mismatch for {cname}"
                lines.append(f"> [!CAUTION]\n> {msg}")
                emit_summary(lines, summary_file)
                print(msg, file=sys.stderr)
                return 1
            c_sha = parse_sha256_text(http_get_bytes(c_check["browser_download_url"]), cname)
            if c_sha != cp["sha256"]:
                msg = f"ERROR: upstream standalone CLI .sha256 mismatch for {cname}"
                lines.append(f"> [!CAUTION]\n> {msg}")
                emit_summary(lines, summary_file)
                print(msg, file=sys.stderr)
                return 1
        cdn_manifest_url = f"https://dl.aa4c.com/releases/{local_tag}/manifest.json"
        cdn_manifest = json.loads(http_get_bytes(cdn_manifest_url).decode("utf-8"))
        if cdn_manifest.get("tag") != local_tag or cdn_manifest.get("commit") != local_release["commit"]:
            msg = f"ERROR: dl.aa4c.com manifest mismatch for {local_tag}"
            lines.append(f"> [!CAUTION]\n> {msg}")
            emit_summary(lines, summary_file)
            print(msg, file=sys.stderr)
            return 1
        lines.append(f"- 独立 CLI（{len(cli_packages)} 件）与 `dl.aa4c.com` 发布清单同步一致。")

    # 2. 若上游有新版本，只输出审阅提示，绝不静默改写线上清单。
    if preview and preview["tag_name"] != local_tag:
        lines.append("")
        lines.append(
            f"> [!IMPORTANT]\n> 检测到上游新预览版 `{preview['tag_name']}`（发布时间 {preview.get('published_at')}）。"
            "请人工复核三平台资产、导出最新 `aa4c commands --json` 并更新 `static/releases/` 与 `static/agents/` 后经 PR 合入。"
        )
    if stable and index.get("stable") is None:
        lines.append("")
        lines.append(
            f"> [!IMPORTANT]\n> 检测到上游首个正式版 `{stable['tag_name']}`，可按流程开启 `stable` 通道并评审移除预览 `noindex`。"
        )

    emit_summary(lines, summary_file)
    return 0


def emit_summary(lines: list[str], summary_file: str | None) -> None:
    report = "\n".join(lines) + "\n"
    print(report)
    if summary_file:
        with open(summary_file, "a", encoding="utf-8") as fh:
            fh.write(report)


def main() -> int:
    parser = argparse.ArgumentParser(description="Verify AA4C website release manifests.")
    parser.add_argument("--verify-local", action="store_true", help="Validate local release manifests offline.")
    parser.add_argument("--check-upstream", action="store_true", help="Compare local manifest with public GitHub Releases.")
    parser.add_argument("--summary-file", default=None, help="Optional Markdown file path (e.g., GITHUB_STEP_SUMMARY).")
    args = parser.parse_args()

    repo_root = Path(__file__).resolve().parent.parent
    if args.check_upstream:
        return check_upstream(repo_root, args.summary_file)
    verify_local(repo_root)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
