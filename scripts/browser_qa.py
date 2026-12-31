"""Optional local Chrome QA for the compiled website. No external calls."""
from __future__ import annotations

from pathlib import Path
from urllib.parse import urlsplit
import sys
import json


def load_expected_command_ids(site_root: Path) -> set[str]:
    """从构建产物 agents/index.json 动态定位命令清单，返回唯一命令 ID 集合并核验数量一致。"""
    index_path = site_root / "agents/index.json"
    index = json.loads(index_path.read_text(encoding="utf-8"))
    channel = index.get("stable") or index.get("preview")
    assert isinstance(channel, dict), "agents/index.json missing active channel"
    commands_rel = (channel.get("registry") or channel.get("commands", "")).lstrip("/")
    assert commands_rel, "agents/index.json channel missing registry path"
    commands_path = site_root / commands_rel
    commands_doc = json.loads(commands_path.read_text(encoding="utf-8"))
    raw_items = commands_doc["commands"] if isinstance(commands_doc, dict) else commands_doc
    ids = [item["id"] for item in raw_items]
    id_set = set(ids)
    assert len(ids) == len(id_set), f"duplicate command ids in {commands_path}"
    declared_count = channel.get("command_count")
    assert declared_count == len(id_set), (
        f"command_count mismatch: index={declared_count} vs manifest={len(id_set)}"
    )
    return id_set


def assert_rendered_commands_match(rendered_ids: list[str], expected_ids: set[str]) -> None:
    """校验页面实际渲染的命令 ID 集合与构建清单 100% 精确一致（能抓出漏项、多余、错名与重复）。"""
    assert len(rendered_ids) == len(set(rendered_ids)), (
        f"duplicate rendered command ids on /agents/commands/: {len(rendered_ids)} != {len(set(rendered_ids))}"
    )
    rendered_set = set(rendered_ids)
    missing = sorted(expected_ids - rendered_set)
    extra = sorted(rendered_set - expected_ids)
    assert not missing and not extra, (
        f"rendered commands diverge from manifest (missing={missing[:5]}, extra={extra[:5]})"
    )


def main() -> None:
    from playwright.sync_api import sync_playwright

    root = Path("public").resolve()
    offline = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else None
    expected_command_ids = load_expected_command_ids(root)
    origin = "https://aa4c.test"
    paths = sorted("/" + str(p.relative_to(root)).replace("index.html", "") for p in root.rglob("*.html"))
    headers = (root / "_headers").read_text().strip().split("\n\n")
    failures = []

    def load(route):
        url = route.request.url
        if not url.startswith(origin + "/") or "TEST_FRAGMENT" in url:
            failures.append(url)
            return route.abort()
        path = urlsplit(url).path
        local = root / path.lstrip("/")
        if local.is_dir():
            local = local / "index.html"
        assert local.is_relative_to(root) and local.is_file(), local
        rules = {}
        for group in headers:
            scope, *lines = group.splitlines()
            matched = path.startswith(scope[:-1]) if scope.endswith("*") else path == scope
            if matched:
                for line in lines:
                    key, value = line.strip().split(": ", 1)
                    rules[key] = (rules[key] + ", " if key in rules else "") + value
        route.fulfill(path=local, headers=rules)

    with sync_playwright() as play:
        try:
            browser = play.chromium.launch(channel="chrome")
        except Exception:
            browser = play.chromium.launch()
        print("Browser", browser.version, f"(expected {len(expected_command_ids)} commands)", flush=True)
        count = 0
        for w, scheme, js in [
            (320, "light", True),
            (390, "dark", False),
            (768, "light", True),
            (1024, "dark", True),
            (1440, "light", False),
            (1440, "light", True),
        ]:
            page = browser.new_page(
                viewport=dict(width=w, height=850),
                color_scheme=scheme,
                java_script_enabled=js,
            )
            page.route("**/*", load)
            page.on("console", lambda msg: failures.append(msg.text) if msg.type == "error" else None)
            page.on("pageerror", lambda err: failures.append(str(err)))
            page.set_default_timeout(3500)
            for path in paths:
                secret = "#TEST_FRAGMENT" if path in ("/i/", "/s/") else ""
                page.goto(origin + path + secret)
                page.locator("h1").wait_for()
                if secret:
                    assert page.url.endswith(secret) and not page.locator("script").count()
                    assert "TEST_FRAGMENT" not in page.content()
                if path in ("/", "/install/", "/download/", "/docs/faq/", "/agents/commands/"):
                    page.locator("details:not(.mobile) summary").first.click()
                    assert page.locator("details[open]:not(.mobile)").count()
                if path == "/agents/":
                    for i in ("dupe", "denied", "queued", "done"):
                        page.locator('label[for="' + i + '"]').click()
                        assert page.locator(".answers section:visible").count() == 1
                        assert page.locator("#" + i).is_checked()
                if path == "/agents/commands/":
                    rendered_ids = page.locator(".command").evaluate_all(
                        "els => els.map(e => e.getAttribute('id') || '')"
                    )
                    assert_rendered_commands_match(rendered_ids, expected_command_ids)
                    assert page.locator(".filters").is_visible() == js
                    if js:
                        search = page.locator(".filters input")
                        search.fill("需本人")
                        page.locator("select").select_option(label="act")
                        assert page.locator(".command:visible").count() == 1
                        assert page.locator(".command:visible").get_attribute("id") == "proximity.handoff"
                        page.locator(".filters button").click()
                        search.fill("发送文件")
                        visible_send = page.locator(".command:visible").evaluate_all(
                            "els => els.map(e => e.getAttribute('id') || '')"
                        )
                        assert "send.files" in visible_send
                        search.fill("absent_command")
                        assert not page.locator(".command:visible").count()
                        page.goto(origin + path + "#transfers.show")
                        page.wait_for_selector('[id="transfers.show"][open]')
                if w < 940 and path == "/":
                    page.locator(".mobile summary").focus()
                    page.keyboard.press("Enter")
                    assert page.locator(".mobile nav").is_visible()
                    page.keyboard.press("Enter")
                if js:
                    bad = page.evaluate("document.documentElement.scrollWidth - innerWidth")
                    if bad > 1:
                        failures.append((path, w, bad))
                count += 1
            page.close()
        if offline:
            page = browser.new_page()
            page.on("request", lambda req: failures.append(req.url) if req.url.startswith("http") else None)
            for path in paths:
                p = offline / path.lstrip("/")
                if p.is_dir():
                    p = p / "index.html"
                page.goto(p.as_uri())
                page.locator("h1").wait_for()
                assert page.evaluate("document.styleSheets.length") and page.evaluate(
                    "[...document.images].filter(x=>x.loading!=='lazy').every(x=>x.naturalWidth>0)"
                )
            print("Opened", len(paths), "local HTML files")
        browser.close()
        print(count, "page checks", len(failures), "issues", failures[:5])
        assert not failures


if __name__ == "__main__":
    main()
