# Website (`docs/`)

Static site on GitHub Pages: `index.html` (the story), `changelog.html`, `privacy.html`, `404.html`, with `assets/site.css`, `assets/site.js`, self-hosted fonts in `assets/fonts/` and screenshots in `assets/screens/`. No framework, no build step, no third-party requests. The redesign plan is [plan.md](plan.md).

## Rules
- Nothing loads from another site (`scripts/check-site.py` fails on it). Fonts are Newsreader (OFL, subset) and the system font stack.
- Budgets (checked): CSS 45 KB, JS 15 KB, each page 70 KB, each video 2.5 MB.
- Colours and type are tokens on `:root` in `site.css`; dark mode through `prefers-color-scheme`. `?theme=light` or `?theme=dark` forces a theme for previews and also picks the matching screenshots.
- Motion is off under Reduce Motion. Every animated scene is HTML/CSS/JS over a real screenshot or built from HTML, so it stays sharp at any pixel density.
- Screenshots are 1600 px wide WebP (800 px variants in `srcset`). Show windows no wider than about 800 CSS px so they stay crisp on 2x displays.

## Each release
1. Version in four places in `index.html`: the nav badge (`1.2.2`), the hero note, the download card title, and the `aria-label` on the badge.
2. Add the release to `changelog.html` (and its jump list).
3. Refresh screenshots with `scripts/sync-site-assets.sh` when the UI changed.
4. Re-record the hero loop with `scripts/record-site-loop.sh` only if the UI changed noticeably.
5. `python3 scripts/check-site.py docs`.

## Preview
`cd docs && python3 -m http.server 8765`, then open `http://localhost:8765/`.
