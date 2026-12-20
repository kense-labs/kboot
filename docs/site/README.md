# The KBoot Documentation Site Generator

This directory (`docs/site/`) builds the bilingual (English / 简体中文) KBoot documentation website using the exact **KUI design system** and **Pandoc static generator pipeline** shared with `klang`.

## Build & Verify Locally

```bash
python3 docs/site/build.py --out build/site --check
# or via Makefile:
make site
```

Requirements:
- Python 3.9+
- Pandoc 2.11+ on `PATH` (or `/opt/homebrew/bin/pandoc` on macOS)

The `--check` flag scans every generated HTML page and verifies that **every internal link, asset path, and `#fragment` anchor exists**, failing the build on any broken reference.

## Files in `docs/site/`

| File | Role |
|---|---|
| `build.py` | Discovers all EN/ZH Markdown pages, syntax-highlighted `.k`/`.kcl`/`.tla` source pages, generates native dark SVGs, injects KUI navigation/footer/pager, and runs `--check` |
| `landing.py` | Renders the flagship KUI landing cover, 3D pillar reel, interactive 4-tab KBoot studio, benchmark telemetry explorer, architecture atlas, and companion guide bot |
| `kui_shell.py` | Unified Kense/KUI sticky topbar island, Products/Developers mega-menus, theme wipe toggle, accent picker, and EN/中文 switcher |
| `template.html` | KUI page shell with mobile drawer, left sidebar, TOC drawer, sticky right outline, `⌘K` search modal, and diagram lightbox |
| `style.css` | Shared KUI design system tokens (light/dark themes, 6 accent presets + custom HSV color) |
| `site.js` | Theme wipe animation, HSV accent editor, interactive KBoot studio, benchmark explorer, lightbox, copy headers, and companion guide bot |
| `search.js` & `generate_search.py` | Zero-dependency client-side bilingual fuzzy search (`⌘K` / `/`) |
| `links.lua` | Pandoc Lua filter rewriting `.md`, `.k`, `.kcl`, `.tla`, and `LICENSE` links to their static `.html` outputs |
| `klang.xml` | KDE syntax definition for K source highlighting in Pandoc |

## GitHub Pages Deployment

`.github/workflows/pages.yml` automatically builds and verifies the site on every push to `main` and publishes `build/site` to GitHub Pages.
