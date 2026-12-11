#!/usr/bin/env python3
"""Validate the static website in docs/: local references exist, images declare alt/width/height, anchors resolve.

Usage: python3 scripts/check-site.py [SITE_DIR]   (default: docs). Exits 1 with a list of problems.
"""
from __future__ import annotations

import re
import sys
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urlsplit


class Page(HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self.refs: list[tuple[str, str]] = []  # (kind, value)
        self.ids: set[str] = set()
        self.problems: list[str] = []
        self.has_title = False
        self.has_description = False
        self.headings: list[int] = []
        self.external: list[str] = []

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        a = {k: v or "" for k, v in attrs}
        if "id" in a:
            self.ids.add(a["id"])
        if tag == "title":
            self.has_title = True
        if len(tag) == 2 and tag[0] == "h" and tag[1] in "123456":
            self.headings.append(int(tag[1]))
        # Anything the page loads must come from the site itself (the privacy claim covers the website too).
        loads = (tag == "script" and a.get("src")) or (tag in ("img", "source", "video", "audio", "iframe") and (a.get("src") or a.get("srcset"))) or (
            tag == "link" and a.get("rel", "") in ("stylesheet", "preload", "icon", "apple-touch-icon", "prefetch") and a.get("href"))
        if loads:
            for value in (a.get("src") or a.get("srcset") or a.get("href") or "").split(","):
                value = value.strip().split(" ")[0]
                if value.startswith(("http://", "https://", "//")):
                    self.external.append(value)
        if tag == "meta" and a.get("name") == "description" and a.get("content"):
            self.has_description = True
        if tag == "img":
            for required in ("alt", "width", "height"):
                if required not in a:
                    self.problems.append(f"<img src={a.get('src', '?')}> is missing {required}")
        for key in ("src", "href", "poster"):
            if key in a and a[key]:
                self.refs.append((key, a[key]))
        if "srcset" in a:
            for part in a["srcset"].split(","):
                if part.strip():
                    self.refs.append(("srcset", part.strip().split()[0]))


def local(ref: str) -> str | None:
    parts = urlsplit(ref)
    if parts.scheme or parts.netloc or ref.startswith(("mailto:", "data:", "#", "javascript:")):
        return None
    return unquote(parts.path)


def main() -> int:
    root = Path(sys.argv[1] if len(sys.argv) > 1 else "docs").resolve()
    problems: list[str] = []
    pages = sorted(root.glob("*.html"))
    if not pages:
        problems.append(f"no HTML pages in {root}")
    for page_path in pages:
        page = Page()
        page.feed(page_path.read_text(encoding="utf-8"))
        problems += [f"{page_path.name}: {p}" for p in page.problems]
        if not page.has_title:
            problems.append(f"{page_path.name}: missing <title>")
        if not page.has_description:
            problems.append(f"{page_path.name}: missing meta description")
        problems += [f"{page_path.name}: loads {url} from another site" for url in page.external]
        if page.headings.count(1) != 1:
            problems.append(f"{page_path.name}: expected one <h1>, found {page.headings.count(1)}")
        for before, after in zip(page.headings, page.headings[1:]):
            if after > before + 1:
                problems.append(f"{page_path.name}: heading level jumps from h{before} to h{after}")
                break
        for kind, ref in page.refs:
            if ref.startswith("#"):
                if ref[1:] and ref[1:] not in page.ids:
                    problems.append(f"{page_path.name}: anchor {ref} has no target")
                continue
            path = local(ref)
            if path is None or path == "":
                continue
            target = (root / path.lstrip("/")) if path.startswith("/") else (page_path.parent / path)
            if not target.resolve().exists():
                problems.append(f"{page_path.name}: {kind} {ref} does not exist")
    budgets = {"assets/site.css": 45_000, "assets/site.js": 15_000}
    indexable = [p for p in pages if p.name != "404.html"]
    # The current version is the one in index.html's JSON-LD; any other 1.x.y on a page outside the changelog is stale.
    found = re.search(r'"softwareVersion":"([0-9.]+)"', (root / "index.html").read_text(encoding="utf-8")) if (root / "index.html").exists() else None
    current = found.group(1) if found else ""
    if not current:
        problems.append("index.html has no softwareVersion in its JSON-LD")
    sitemap = (root / "sitemap.xml").read_text(encoding="utf-8") if (root / "sitemap.xml").exists() else ""
    for page_path in indexable:
        loc = "https://dsameendra.github.io/earmark/" + ("" if page_path.name == "index.html" else page_path.name)
        if f"<loc>{loc}</loc>" not in sitemap:
            problems.append(f"sitemap.xml does not list {loc}")
        text = page_path.read_text(encoding="utf-8")
        for needle, label in (('rel="canonical"', "canonical link"), ('property="og:image"', "og:image"), ('name="theme-color"', "theme-color"),
                              ('name="twitter:card"', "twitter:card"), ('property="og:title"', "og:title")):
            if needle not in text:
                problems.append(f"{page_path.name}: missing {label}")
        # Stale or untrue claims must not come back (version strings are allowed on the changelog only).
        for stale in ("Sign in with ChatGPT", "100% local", "100 % local", "fully offline", "never connects"):
            if stale in text and page_path.name != "changelog.html":
                problems.append(f"{page_path.name}: contains the stale claim {stale!r}")
        if page_path.name != "changelog.html":
            for old in re.findall(r"\b1\.[0-9]+\.[0-9]+\b", text):
                if old != current:
                    problems.append(f"{page_path.name}: mentions the old version {old}")
                    break
    og = root / "assets/og.png"
    if not og.exists() or og.stat().st_size < 1000:
        problems.append("assets/og.png is missing")
    for name, limit in budgets.items():
        file = root / name
        if file.exists() and file.stat().st_size > limit:
            problems.append(f"{name} is {file.stat().st_size} bytes, over the {limit} byte budget")
    for page_path in pages:
        if page_path.stat().st_size > 70_000:
            problems.append(f"{page_path.name} is {page_path.stat().st_size} bytes, over the 70000 byte budget")
    for video in sorted((root / "assets").glob("**/*.mp4")) + sorted((root / "assets").glob("**/*.webm")):
        if video.stat().st_size > 2_500_000:
            problems.append(f"{video.relative_to(root)} is {video.stat().st_size} bytes, over the 2.5 MB budget")
    css = root / "assets/site.css"
    if css.exists() and "prefers-reduced-motion" not in css.read_text(encoding="utf-8"):
        problems.append("assets/site.css has no prefers-reduced-motion rule")
    for name in ("robots.txt", "sitemap.xml", ".nojekyll"):
        if not (root / name).exists():
            problems.append(f"missing {name}")
    for problem in problems:
        print(f"site: {problem}")
    print(f"site check: {len(pages)} page(s), {len(problems)} problem(s)")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
