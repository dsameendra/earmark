#!/usr/bin/env python3
"""Regenerate the release list in docs/changelog.html from CHANGELOG.md (the source of truth).

Usage: python3 scripts/build-site-changelog.py [CHANGELOG.md]
Release dates come from `gh release list` (UTC) and are kept in DATES below; add a line for a new release.
The text between <!-- releases:start --> and <!-- releases:end --> in docs/changelog.html is replaced.
"""
from __future__ import annotations

import html
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DATES = {
    "1.2.7": "2026-12-12", "1.2.6": "2026-12-11", "1.2.5": "2026-12-07", "1.2.4": "2026-12-07", "1.2.3": "2026-12-05", "1.2.2": "2026-11-27",
    "1.2.1": "2026-11-27", "1.2.0": "2026-11-27", "1.1.3": "2026-11-26", "1.1.2": "2026-11-26", "1.1.1": "2026-11-26",
    "1.1.0": "2026-11-25", "1.0.1": "2026-11-23", "1.0.0": "2026-11-23",
}
MONTHS = "January February March April May June July August September October November December".split()


def long_date(iso: str) -> str:
    y, m, d = iso.split("-")
    return f"{int(d)} {MONTHS[int(m) - 1]} {y}"


def inline(text: str) -> str:
    text = html.escape(text, quote=False)
    text = re.sub(r"`([^`]+)`", r"<code>\1</code>", text)
    text = re.sub(r"\*\*(.+?)\*\*", r"<strong>\1</strong>", text)
    text = re.sub(r"\[([^\]]+)\]\((https?://[^)]+)\)", r'<a href="\2">\1</a>', text)
    return text


def render(body: list[str]) -> str:
    out: list[str] = []
    bullets: list[str] = []
    para: list[str] = []

    def flush() -> None:
        nonlocal bullets, para
        if para:
            out.append("<p>" + inline(" ".join(para)) + "</p>")
            para = []
        if bullets:
            out.append("<ul>" + "".join(f"<li>{inline(b)}</li>" for b in bullets) + "</ul>")
            bullets = []

    for line in body:
        if line.startswith("### "):
            flush()
            out.append(f"<h3>{inline(line[4:])}</h3>")
        elif line.startswith("- "):
            if para:
                flush()
            bullets.append(line[2:])
        elif line.strip() == "":
            flush()
        elif bullets and line.startswith("  "):
            bullets[-1] += " " + line.strip()
        else:
            if bullets:
                flush()
            para.append(line.strip())
    flush()
    return "\n".join(out)


def main() -> int:
    source = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "CHANGELOG.md"
    sections: list[tuple[str, list[str]]] = []
    for line in source.read_text(encoding="utf-8").splitlines():
        m = re.match(r"## (\d+\.\d+\.\d+)", line)
        if m:
            sections.append((m.group(1), []))
        elif sections:
            sections[-1][1].append(line)
    if not sections:
        print("no releases found", file=sys.stderr)
        return 1
    jump = " ".join(f'<a href="#v{v.replace(".", "-")}">{v}</a>' for v, _ in sections)
    blocks = [f'<nav class="jump" aria-label="Jump to a release">{jump}</nav>']
    for version, body in sections:
        if version not in DATES:
            print(f"missing date for {version}", file=sys.stderr)
            return 1
        iso = DATES[version]
        blocks.append(
            f'<section class="release" id="v{version.replace(".", "-")}" aria-labelledby="h-{version.replace(".", "-")}">'
            f'<header><h2 id="h-{version.replace(".", "-")}">{version}</h2><time datetime="{iso}">{long_date(iso)}</time></header>'
            f'<div class="body">{render(body)}</div></section>'
        )
    page = ROOT / "docs/changelog.html"
    text = page.read_text(encoding="utf-8")
    new = re.sub(r"(<!-- releases:start -->).*?(<!-- releases:end -->)", lambda m: m.group(1) + "\n" + "\n".join(blocks) + "\n" + m.group(2), text, flags=re.S)
    if new == text and "<!-- releases:start -->" not in text:
        print("markers missing in docs/changelog.html", file=sys.stderr)
        return 1
    page.write_text(new, encoding="utf-8")
    print(f"wrote {len(sections)} releases")
    return 0


if __name__ == "__main__":
    sys.exit(main())
