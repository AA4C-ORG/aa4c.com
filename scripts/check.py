"""Offline, read-only static security and integrity checks. Run from repo root after `zola build`."""
import collections
from html.parser import HTMLParser
import json
from pathlib import Path
import re
import sys
from urllib.parse import unquote, urlsplit

root = Path(sys.argv[1] if len(sys.argv) > 1 else "public").resolve()
paths = list(root.rglob("*.html"))
assert paths and (root / "index.html").exists(), "missing built HTML pages"
assert (root / "404.html").is_file(), "missing top-level 404.html (required to avoid SPA 200 fallback)"

# 未提供真实签名证书前，严禁发布虚假的 /.well-known/ 占位文件。
well_known = root / ".well-known"
if well_known.exists():
    for wk_file in well_known.rglob("*"):
        if wk_file.is_file():
            text = wk_file.read_text(errors="ignore")
            assert not re.search(r"TODO|REPLACE|PLACEHOLDER|00:00:00", text, re.I), (
                f"placeholder well-known file forbidden: {wk_file}"
            )

CANONICAL_ORIGIN = "https://aa4c.com"
links = []
anchors = {}


def check_local(href, base):
    part = urlsplit(href)
    assert not part.netloc and not part.scheme, (href, base)
    path = unquote(part.path)
    target = (root / path.lstrip("/") if path.startswith("/") else base.parent / path) if path else base
    target = target.resolve()
    if target.is_dir():
        target = target / "index.html"
    assert target.is_relative_to(root) and target.is_file(), (base, href)
    return target, part.fragment


class Parser(HTMLParser):
    def handle_starttag(self, tag, pairs):
        attrs = dict(pairs)
        assert tag not in ("iframe", "base", "object", "embed", "form", "style"), (page, tag)
        assert not any(k.startswith("on") or k == "style" for k in attrs), page
        if tag == "script":
            assert not landing and attrs.get("src", "").endswith("/assets/tools.js"), page
        if tag == "img":
            assert "alt" in attrs, page
        if tag == "h1":
            self.heads += 1
        if "id" in attrs:
            assert attrs["id"] not in anchors[page], page
            anchors[page].add(attrs["id"])
        if tag == "link" and attrs.get("rel") == "canonical":
            assert not landing and page.name != "404.html", f"canonical forbidden on {page}"
            href = attrs.get("href", "")
            assert href.startswith(CANONICAL_ORIGIN + "/"), (page, href)
            local_path = href[len(CANONICAL_ORIGIN):]
            check_local(local_path, page)
            return
        for attr in ("href", "src", "srcset", "poster", "action"):
            if attr not in attrs:
                continue
            v = attrs[attr]
            if tag == "a" and not landing and (
                v.startswith("https://github.com/AA4C-ORG/AA4C")
                or v.startswith("https://dl.aa4c.com/")
                or v in ("mailto:dev@aa4c.com", "mailto:support@aa4c.com")
            ):
                if v.startswith("https://"):
                    rel_tokens = set(attrs.get("rel", "").split())
                    assert {"noopener", "noreferrer"} <= rel_tokens, (
                        f"external link missing rel='noopener noreferrer': {page} -> {v}"
                    )
                continue
            dest, frag = check_local(v, page)
            if landing:
                assert not frag and not urlsplit(v).query
            links.append((page, dest, frag))


for page in paths:
    landing = page.parent in (root / "i", root / "s")
    anchors[page] = set()
    html = page.read_text()
    parser = Parser()
    parser.heads = 0
    parser.feed(html)
    parser.close()
    assert parser.heads == 1, (page, parser.heads)
    if landing:
        assert "no-referrer" in html and "原消息" in html and "Agent" in html
        assert "微信" in html and "系统浏览器" in html and "粘贴" in html
        assert "<script" not in html.lower(), f"script tag forbidden on landing page {page}"

for origin, dest, frag in links:
    if frag:
        assert frag in anchors[dest], (origin, dest, frag)


def read(name):
    return json.loads((root / name.lstrip("/")).read_text())


index = read("agents/index.json")
ref = index["preview"]
tasks = read(ref["tasks"])
cmds = read(ref["registry"])
release = read(ref["artifacts"])
install_spec = read(ref["install"])
assert index["constraints"]["web_execution"] is False
assert tasks["version"] == ref["version"] == release["tag"] == install_spec["version"]
assert tasks["source_commit"] == ref["commit"] == release["commit"] == install_spec["source_commit"]
assert install_spec["release_manifest"] == ref["artifacts"]
assert (root / "install/index.html").is_file(), "missing /install/ page"
assert (root / "install.md").is_file(), "missing /install.md plain doc"
assert (root / "install.sh").is_file(), "missing /install.sh"
assert (root / "install.sh.sha256").is_file(), "missing /install.sh.sha256"
assert (root / "install.ps1").is_file(), "missing /install.ps1"
assert (root / "install.ps1.sha256").is_file(), "missing /install.ps1.sha256"
assert (root / "keys/release-signing.pub").is_file(), "missing /keys/release-signing.pub"

# Verify embedded signing key in installers matches static/keys/release-signing.pub byte-for-byte
import hashlib

pub_key_line = (root / "keys/release-signing.pub").read_text(encoding="utf-8").strip()
assert "release@aa4c.com" in pub_key_line and "ssh-ed25519 " in pub_key_line
for inst_name in ("install.sh", "install.ps1"):
    inst_bytes = (root / inst_name).read_bytes()
    inst_text = inst_bytes.decode("utf-8")
    assert pub_key_line in inst_text, f"{inst_name} embedded key diverged from keys/release-signing.pub"
    calc_sha = hashlib.sha256(inst_bytes).hexdigest()
    sha_line = (root / f"{inst_name}.sha256").read_text(encoding="utf-8").strip()
    assert sha_line == f"{calc_sha}  {inst_name}", (
        f"{inst_name}.sha256 mismatch: expected '{calc_sha}  {inst_name}', got '{sha_line}'"
    )

install_html = (root / "install/index.html").read_text()
install_md = (root / "install.md").read_text()
assert ref["version"] in install_html and ref["version"] in install_md
assert release["preview"] is True
ids = {c["id"] for c in cmds}
assert len(ids) == ref["command_count"] == len(cmds)
assert ids == set(json.loads(Path("data/labels.zh.json").read_text()))
assert ids <= anchors[root / "agents/commands/index.html"]
assert all(c["human_step"] for c in cmds if c["tier"] == "trust")
for t in tasks["tasks"]:
    assert set(t["commands"]) <= ids
    assert set(t["inspect_first"]) <= set(t["commands"])
    assert all(c["tier"] == "read" for c in cmds if c["id"] in t["inspect_first"])
    assert t["stop_if"] and t["success_check"]
    assert (root / t["guide"].lstrip("/") / "index.html").is_file()
install_by_pkg = {t["package"]: t for t in install_spec["targets"]}
assert len(install_by_pkg) == len(release["packages"])
for p in release["packages"]:
    assert re.fullmatch(r"[0-9a-f]{64}", p["sha256"]) and p["digest"] == "sha256:" + p["sha256"]
    assert p["url"] == "https://github.com/AA4C-ORG/AA4C/releases/download/" + ref["version"] + "/" + p["name"]
    assert p["checkurl"] == p["url"] + ".sha256"
    assert p["sha256"] in (root / "download/index.html").read_text()
    assert p["sha256"] in install_html and p["sha256"] in install_md
    it = install_by_pkg[p["name"]]
    assert it["sha256"] == p["sha256"] and it["target"] == p["target"]
    assert it["components"] == p["components"] and it["verify_args"] == p["verify_args"]
    if "cdn_url" in p:
        assert p["cdn_url"] == "https://dl.aa4c.com/releases/" + ref["version"] + "/" + p["name"]

cli_packages = release.get("cli_packages")
if cli_packages is not None:
    assert len(cli_packages) == len(release["packages"])
    download_html = (root / "download/index.html").read_text()
    for cp in cli_packages:
        assert re.fullmatch(r"[0-9a-f]{64}", cp["sha256"])
        assert re.fullmatch(r"[0-9a-f]{64}", cp["binary_sha256"])
        assert cp["url"] == "https://dl.aa4c.com/releases/" + ref["version"] + "/" + cp["name"]
        assert cp["github_url"] == "https://github.com/AA4C-ORG/AA4C/releases/download/" + ref["version"] + "/" + cp["name"]
        assert cp["sha256"] in download_html and cp["sha256"] in install_html

headers_text = (root / "_headers").read_text()
assert "connect-src 'none'" in headers_text
assert "Cross-Origin-Opener-Policy: same-origin" in headers_text
for section_path in ("/i", "/i/*", "/s", "/s/*"):
    assert f"\n{section_path}\n" in headers_text, f"missing _headers section for {section_path}"
assert headers_text.count("script-src 'none'") >= 4
assert headers_text.count("Cache-Control: no-store") >= 4
assert not re.search(r"@import|url\s*\(", (root / "assets/web.css").read_text(), re.I)

print(
    len(paths),
    "pages",
    len(links),
    "internal references",
    len(ids),
    "commands",
    dict(collections.Counter(c["tier"] for c in cmds)),
    len(tasks["tasks"]),
    "tasks",
    len(release["packages"]),
    "packages",
)
