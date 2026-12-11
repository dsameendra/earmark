# Website (`docs/`)

Static site on GitHub Pages: `index.html` (the story: hero, capture, feature tabs, what's new, privacy, install, FAQ), `changelog.html` (generated from `CHANGELOG.md`), `privacy.html`, `404.html`, plus `sitemap.xml`, `robots.txt` and `assets/og.png` (1200x630). `assets/site.css`, `assets/site.js`, self-hosted fonts and screenshots in `assets/screens/`. No framework, no third-party requests. The first redesign plan is [plan.md](plan.md); the 1.2.6 redesign replaced its visuals and structure.

## Rules
- Nothing loads from another site (`scripts/check-site.py` fails on it). Fonts are Newsreader (OFL, subset) and the system stack.
- Budgets (checked): CSS 45 KB, JS 15 KB, each page 70 KB, each video 2.5 MB. `check-site.py` also requires canonical, og:image, theme-color and twitter:card on indexable pages, a sitemap entry for every page, and rejects stale claims ("Sign in with ChatGPT", "100% local", an old version string outside the changelog).
- Screenshots are real UI-test captures only, never mock-ups. 1600 px WebP with 800 px variants in `srcset`; light and dark through `<picture><source data-dark>` (the script widens or narrows its media query when the visitor toggles the theme).
- Content is visible without JavaScript. Reveal animations hide content only after the script has proved IntersectionObserver works (class `reveal-on`), with a 1.5 s timer that shows everything. Feature tabs are stacked panels without JS; the script turns them into a tablist. Reduced Motion, Reduce Transparency, Increase Contrast and forced colours are handled in `site.css`.
- Privacy wording is one canonical paragraph, identical in README, `index.html`, `privacy.html` and the in-app copy: "Earmark works on your Mac by default. If you set up another AI provider for summaries or chat, transcript text, and any notes or file text you include, are sent to that provider. Audio and video never leave your Mac. There is no Earmark account, no analytics and no cloud transcription."
- No speed numbers unless a spec or the changelog backs them.
- `?theme=light` or `?theme=dark` forces a theme for previews.

## Each release
1. Version string (`1.2.6`) in `index.html` (pill, download card, closing call to action, JSON-LD `softwareVersion`) and the footer of every page; the DMG name in the install steps.
2. Add the release date to `DATES` in `scripts/build-site-changelog.py`, then `python3 scripts/build-site-changelog.py` to regenerate `changelog.html` from `CHANGELOG.md`.
3. Refresh screenshots from a UI-test result bundle with `scripts/export-site-shots.sh <ui.xcresult>` when the UI changed (check each image for the grey "Extensions." notification overlay and stale labels before committing).
4. Update `lastmod` in `sitemap.xml`, bump the `?v=` query on `site.css` and `site.js` when they changed.
5. `python3 scripts/check-site.py docs`, then look at light and dark renders at 1440 and 390 px (headless Chrome with real scrolling, no JS, reduced motion).

## Preview
`cd docs && python3 -m http.server 8765`, then open `http://localhost:8765/`.
