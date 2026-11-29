# Specs

Product, architecture and decision records. Read `CLAUDE.md` first for the rules that apply to all work.

| Folder | What it holds | Naming |
|---|---|---|
| [`product/`](product) | [Product](product/product.md), [architecture](product/architecture.md), [contracts](product/contracts.md) and the [milestone task list](product/tasks.md) | one file per topic |
| [`features/`](features) | One spec per feature area | `NN-feature-name.md`, numbered in reading order |
| [`adr/`](adr) | Architecture decision records | `ADR-NNN-title.md`, never renumbered |
| [`changes/`](changes) | Change requests for frozen `AppCore` contracts and cross-cutting changes | `SCR-NNN-title.md`, next free number |
| [`design/`](design) | Design sources: [`m8/`](design/m8) (UI overhaul, brand, mockups, review shots) and [`workspace/`](design/workspace) (1.2 workspace) | one folder per design generation |
| [`research/`](research) | Evidence behind engine, language and model choices | topic notes at the top level, per-release evidence in `<version>/` |
| [`releases/`](releases) | Plans and release notes | `<version>/plan.md` and `<version>/notes.md` |
| [`qa/`](qa) | Living QA documents ([manual checklist](qa/manual.md), [release procedure](qa/release.md)) and dated records in [`archive/`](qa/archive) | dated records end in `-YYYY-MM-DD` |

Conventions
- Lower-case kebab-case file names; version numbers are plain `MAJOR.MINOR.PATCH` folders, with no build numbers.
- Link with relative paths. `scripts/check-links.py` (run by `scripts/check.sh`) fails on broken links.
- Add a new record to its folder's index when it is a living document; dated records go to `qa/archive/` once superseded.
