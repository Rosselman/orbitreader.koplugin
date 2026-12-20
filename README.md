# OrbitReader (`orbitreader.koplugin`)

A standalone, reader-only visual overhaul plugin for [KOReader](https://koreader.rocks/) designed to pair seamlessly with [`bookorbit.koplugin`](https://github.com/bookorbit/bookorbit) on color E Ink devices (with a clean grayscale fallback).

## What It Restyles

- **Tap-triggered Reading Cards (`orbit_overlay.lua`):** Floating top and bottom rounded cards with 1-tap **`← BookOrbit`** and **`This book`** pills, `Theme.statusCluster` (Wi-Fi icon, horizontal battery bar, muted `%`, bold clock), quick controls (Light, Wi-Fi, Night Mode, Bookmark, Search), E Ink-safe chapter-tick progress scrubber (drag previews locally, commits once on release) with **`↩ Return to p. N`** jump-back, and `Contents` / `Bookmarks` / `Style` / `Menu` actions.
- **Top-Hung System & Reader Menu (`orbit_sysmenu.lua`):** BookOrbit-matched `Book · Device · System` sheet anchored flush at the top edge (`north`-swipe to dismiss, `0.62` lightened backdrop scrim, grouped `12 dp` hairline cards, header search and status cluster) with curated reader tools, live device controls, and a full dynamic explorer over KOReader's `tab_item_table` (with `touchmenu_instance` shim compatibility).
- **Schema-Driven Bottom Settings Sheet (`orbit_configsheet.lua`):** Replaces KOReader's bottom `ConfigDialog` strip for both `CreOptions` and `KoptOptions` using segmented pills, debounced `[−] value [+]` steppers, font picker row, `⋯` extended pickers, pagination, and conditional `show_func` / `enabled_func` evaluation.
- **Selection & Highlight Card (`orbit_highlight.lua`):** Smart-anchored floating card with 1-tap color swatches, drawer style selector (`Fill` / `Line` / `Strike`), inline note preview, primary actions (`Define`, `Note`, `Copy`, `Search`, `Delete`), and `⋯` overflow for Translate, Wikipedia, and third-party plugin buttons.
- **Adaptive Dictionary & Wikipedia Sheet (`orbit_dict.lua`):** Compact card expanding into a rounded bottom sheet for HTML/long entries and Wikipedia, with dictionary switcher chips, in-place cascade lookup breadcrumbs, `ScrollHtmlWidget`/`ScrollTextWidget` paging, and `VocabBuilder` / plugin button shim support.
- **Navigation & Search Sheets (`orbit_toc.lua`, `orbit_bookmarks.lua`, `orbit_search.lua`, `orbit_list_ui.lua`):** Collapsible Table of Contents, filterable Bookmarks & Highlights browser (`All · Highlights · Notes · Bookmarks` with BookOrbit-safe dogear and note editing), and full-text search results + floating on-page match stepper.
- **Frontlight & Warmth Card (`orbit_frontlight.lua`):** BookOrbit-styled brightness and warmth card with presets and Android/Boox-safe `PowerD` handling (intercepted via `ui.devicelistener.onShowFlDialog`, leaving `Device.showLightDialog` untouched).
- **Optional Reading Footer (`orbit_footer.lua`):** Reversible restyle of KOReader's persistent while-reading progress bar into a rounded BookOrbit track with chapter ticks and muted caption typography (without changing footer height).
- **Dedicated BookOrbit Client Mode (`main.lua`):** Routes `Home` and end-of-book File Browser requests back to BookOrbit when available, while preserving explicit escape hatches.

## BookOrbit Pairing & Safety Guardrails

- **Never modifies `bookorbit.koplugin`:** All code lives in `orbitreader.koplugin/`; BookOrbit updates remain drop-in safe.
- **Strict `ReaderUI` gating:** Inactive outside an open document (`if not self.ui or not self.ui.document then return end`), so `bookorbit.koplugin` owns Home untouched.
- **Dynamic bridge & annotation sync:** Discovers the active reader `bookorbit` instance dynamically inside `pcall` and dispatches standard KOReader annotation/bookmark events (`AnnotationsModified`, `writePdfAnnotation`) so BookOrbit two-way sync stays intact.
- **Zero `G_reader_settings` mutations:** All plugin settings persist in `<settings>/orbitreader.lua`.

## Installation

1. Download or build `orbitreader.koplugin.zip`.
2. Extract so the plugin directory sits at:
   ```text
   koreader/plugins/orbitreader.koplugin/
   ```
3. Restart KOReader. Every surface is individually toggleable under **`Settings → OrbitReader`** (or **`Device → OrbitReader Settings`** inside `OrbitSysMenu`).

## Configuration & Escape Hatches

Independent toggles (all stored in `orbitreader.lua` and reversible at runtime):

| Setting Key | Default | Description |
|---|---|---|
| `overlay_enabled` | `true` | Tap-triggered top and bottom reading cards (`tap_zone`: `center` / `wide` / `top`) |
| `card_style` | `"outline"` | `Outline` or `Soft` card palette (`ui_scale`: `100%`–`120%`) |
| `config_sheet` | `true` | BookOrbit-style bottom settings sheet (`ConfigDialog` replacement) |
| `custom_footer` | `false` | Restyled persistent reading footer progress track |
| `highlight_menu` | `true` | Text-selection and existing-highlight floating card |
| `dict_sheet` | `true` | Adaptive dictionary and Wikipedia card/sheet |
| `toc_sheet` | `true` | Collapsible Table of Contents sheet |
| `bookmarks_sheet` | `true` | Filterable Bookmarks & highlights sheet |
| `search_sheet` | `true` | Full-text search results sheet and match stepper |
| `frontlight_card` | `true` | Frontlight & warmth card (`ui.devicelistener`) |
| `sys_menu` | `true` | Top-hung `Book · Device · System` menu sheet |
| `client_mode` | `true` | Routes `Home` and end-of-book File Browser actions to BookOrbit |

**Stock KOReader escape hatches:**
- Tap **`Stock…`** on `ConfigSheet`, `OrbitHighlight` overflow, `OrbitDict` overflow, `OrbitToc`, `OrbitBookmarks`, `OrbitSearch`, or `OrbitFrontlight`.
- Long-press **`Menu`** on the reading overlay or tap **`Stock Menu…`** in `OrbitSysMenu → System` to open paired stock `TouchMenu` + `ConfigDialog`.
- Tap **`KOReader File Browser`** in `OrbitSysMenu → System` to leave BookOrbit client mode once and open KOReader's file manager.

## Development & Tests

Run LuaJIT 2.1 bytecode compilation and the full stubbed behavioral smoke suite from the repository root:

```bash
python3 tests/run_smoke.py
```

Package a release archive (wrapping the plugin directory cleanly):

```bash
rm -f orbitreader.koplugin.zip
zip -r orbitreader.koplugin.zip orbitreader.koplugin
```

See [ARCHITECTURE.md](ARCHITECTURE.md) for the multi-repo technical audit and module contracts.
