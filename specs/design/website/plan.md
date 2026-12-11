# Website redesign plan (Earmark, 1.3 cycle)

Status: approved by the owner on 2026-11-29 (tone kept, Newsreader kept, privacy and 404 pages added, GitHub Pages URL kept). Animation delivered as live HTML/CSS scenes over real screenshots; a screen-recorded loop of the real app was attempted and dropped because a clean UI-test build needs a full package fetch (see README). Scope: `docs/` (GitHub Pages) and the scripts that build and check it. No app code changes.

## 1. What the reference does, and what we take from it

Reference: ports.graffio.co (fetched HTML and CSS, structure read in full; motion judged from the stylesheet and script names, not watched live).

| It does | We take | We do differently |
|---|---|---|
| Two-beat hero headline, second beat set apart | "Listen once. / Keep what matters." already fits | Animate it word by word |
| The page is a story: a problem, then what you see, then control, then proof, then trust, then download | A seven-chapter arc built around a spoken hour | The chapters follow the user's journey, not a feature list |
| Every visual is the real UI, recreated in HTML/CSS, with numbered callouts | Real screenshots plus annotated HTML overlays | Use our real captures (light and dark), not redrawn UIs, so they never go stale |
| A soft "desktop wall" gradient behind the app windows | A warm paper-and-Ember wall | Ember, not blue; the page-curl mark is the recurring motif |
| Spring easing, reveal on scroll, count-up numbers | Same, behind `prefers-reduced-motion` | Honest numbers only (measured), each with a footnote |
| A "small things" grid, a privacy block, a full FAQ, a footer with changelog | All of it | Add a first-launch guide, because we are self-signed |

## 2. What a good product site is, for Earmark

1. Say the outcome in five seconds: a recording becomes searchable, editable text on your Mac, privately.
2. Show the real product early and often. Earmark's strongest asset is a polished native UI.
3. Tell one story. A visitor who reads only the headlines should understand the product.
4. Make trust a feature. "100% local" is the differentiator, so it gets its own chapter, with what leaves the Mac listed exactly.
5. Be honest about limits (self-signed, macOS 26+, Apple silicon, experimental models). This is already a project rule.
6. One primary action: Download. The version number and requirements sit next to it.
7. Fast and light: static HTML/CSS/JS, no trackers, no third-party requests (keeps the privacy claim true for the site itself).
8. Accessible: semantic landmarks, contrast checked in both themes, keyboard navigation, reduced motion respected.
9. Findable: titles, descriptions, Open Graph cards, sitemap, structured data (SoftwareApplication).

## 3. Story and page structure (`index.html`)

1. **Hero.** "Listen once. Keep what matters." Download button, version badge, "macOS 26+ · Apple silicon · Free". The Home window floats over the paper wall.
2. **The problem.** "An hour of talk. Nothing you can search." Short, human, one line of copy and a quiet waveform that is just noise.
3. **Capture (chapter 1).** Four ways in: Files, Meetings, Live captions, Dictation. Sticky scroll, one panel per way, the matching screenshot changes with the scroll.
4. **Make sense (chapter 2).** The editor: click a word to seek, waveform with speakers and bookmarks, rename speakers, find and replace. Numbered callouts over the editor screenshot.
5. **Understand (chapter 3).** Notes, slides, on-device summary and chat with sources (the 1.2 workspace). "Ask your meeting."
6. **Keep (chapter 4).** Library, folders, pins, export formats.
7. **Every voice.** Languages and models, honestly labelled (Sinhala, experimental tags). A compact table, not a wall of names.
8. **Private by construction.** "It only talks to your Mac." Diagram of what stays, and the two things that use the network (model downloads you start, opt-in update checks).
9. **Small things.** A grid of about ten details (keyboard shortcuts, menu bar, ignore rules, relink, Reduce Motion support, and so on).
10. **Numbers.** Only measured facts with a footnote on method (for example model sizes, memory); no invented stats.
11. **Download.** Steps with the first-launch approval (Open Anyway, or the `xattr` command with a Copy button), checksum line, requirements.
12. **FAQ.** About ten questions, native `<details>`.
13. **Closing call to action and footer.** Changelog, privacy page, GitHub, report a bug, licence.

Other pages: `changelog.html` (restyled, same data), `privacy.html` (new, plain-language, mirrors the in-app claims), `404.html`.

## 4. Brand and visual system

- Keep the Ember `#c44b16` and the paper/ink palette; add a "wall" background of paper with a soft Ember glow in the corners (light) and a warm night wall (dark). Tokens defined once on `:root`, with dark mode through `prefers-color-scheme`.
- Type: Newsreader (serif, self-hosted WOFF2, subset) for headlines, SF/system for UI and body, SF Mono for code. Two-beat headlines: line one in ink, line two in serif italic Ember.
- Motif: the page-curl corner from the icon on cards and section corners; the listening arc as a subtle animated waveform divider.
- Screenshots: real captures in a macOS window frame with soft shadow, light and dark, with HTML callouts.
- Motion: spring easing tokens, reveal on scroll, sticky chapters with IntersectionObserver (CSS scroll-driven animations as progressive enhancement), count-up on numbers. Everything off under `prefers-reduced-motion`.
- Responsive: designed at 390, 768, 1280 and 1600 px; sticky chapters collapse to stacked cards on small screens.

## 5. Technical approach

- Static HTML/CSS/JS in `docs/`, no framework, no build step beyond the existing asset scripts. It keeps Pages deployment, CI and the privacy claim simple.
- Split CSS into tokens, base and sections. Small JS modules (reveal, sticky chapters, copy buttons, theme-aware screenshots), each under 3 KB.
- Self-host the font; no Google Fonts or other external requests. A page-weight budget: HTML under 60 KB, CSS under 40 KB, JS under 15 KB, above-the-fold images under 250 KB (WebP).
- New screenshots by the existing UI-test capture flow (now `scripts/export-site-shots.sh`), plus a few new captures (menu bar, Notes and Chat, summary, first-launch dialog).
- Extend `scripts/check-site.py`: heading order, alt text, size budget, no external hosts, every section id referenced, contrast check of the token pairs, a reduced-motion rule present.
- Verify locally with `python3 -m http.server` and screenshots at four widths in light and dark (headless Chrome or Safari automation, whichever is installed), plus a Lighthouse run if Chrome is available.

## 6. Delivery

Branch `feat/website-redesign`, separate PR, no app code. Milestones, each committed and reviewed with screenshots:

1. Tokens, layout shell, nav and footer, hero, download block.
2. Story chapters 1 to 4 with sticky scroll and callouts.
3. Trust, languages, small things, numbers, FAQ.
4. Privacy page, changelog restyle, 404, SEO, Open Graph image.
5. Accessibility, performance and responsive pass; update the README screenshots and `docs/` links.

Acceptance: Lighthouse 95+ for performance, accessibility, best practices and SEO; passes `check-site.py`; legible and uncluttered at 390 px; passes with Reduce Motion; no third-party requests.

## 7. Decisions for the owner

1. Tone: warm and literary (current), or drier and more technical like the reference?
2. Keep Newsreader for headlines (recommended), or move to a sans-only look?
3. Add a short silent loop of the app in use, under 2 MB (recommended), or screenshots only?
4. Add a privacy page (recommended) and a 404?
5. Keep the GitHub Pages URL for now (a custom domain can come later)?
