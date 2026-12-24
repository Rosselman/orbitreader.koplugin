# OrbitReader (`orbitreader.koplugin`)

Cohesive BookOrbit-inspired monochrome E Ink UI chrome (with color E Ink accent support) for [KOReader](https://koreader.rocks/). Designed as a seamless companion to [BookOrbit](https://github.com/bookorbit/bookorbit) (`bookorbit.koplugin`), and fully usable standalone on any KOReader installation.

## Features

- **Top Quick-Settings & Frontlight Drawer (`orbit_frontlight.lua`, `orbit_overlay.lua`):** Two-card floating reading HUD with 1-tap **`← BookOrbit`**, **`This book`**, and **`⟳ Sync`** pills, quick toggles (Frontlight — short tap opens interactive top card with **Brightness**, **Warmth**, **`Full E Ink Refresh`**, and **`Screen Rotation`**, long-press toggles On/Off; `[↻]` Display fallback when frontlight is off; Wi-Fi; Night Mode; Bookmark; Search), and E Ink-safe chapter-tick progress scrubber with **`↩ Return to p. N`** jump-back.
- **Bottom Reader Sheet & Grouped Lists (`orbit_list_ui.lua`, `orbit_configsheet.lua`, `orbit_toc.lua`, `orbit_bookmarks.lua`, `orbit_search.lua`):** Rounded card lists, segmented tab capsule bars, pill toggles, debounced steppers, collapsible Table of Contents, filterable Bookmarks & Highlights browser (preserving BookOrbit two-way sync), and full-text search sheet + match stepper.
- **System Menu (`orbit_sysmenu.lua`):** Top-hung System-only menu with book/status header, full-width **`← BookOrbit`** return pill, bordered expandable KOReader `tab_item_table` categories (`Navigation`, `Document & Style`, `Settings`, `Tools`, `Search & Lookup`, `KOReader` — with guaranteed `OrbitReader` / `Check for updates` reachability), bottom `KOReader File Browser` / `Exit KOReader` pills, `0.62` lightened backdrop scrim, and `"flashui"` ghost-clearing refreshes. All `"Stock"` / `"Stock…"` escape-hatch buttons have been removed across every UI module.
- **BookOrbit Reader Status Bar (`orbit_footer.lua`):**
  - Pure-`Blitbuffer` DPI-scaled `Theme.StatusIcon` mini-icons (chapter progress `→|`, book pages left, hourglass time left, stopwatch chapter time left, sun frontlight, warm crescent, Wi-Fi signal, RAM chip, bookmark ribbon) with zero external asset dependencies.
  - Proportional horizontal `Theme.BatteryIcon` + regular muted `%` and **bold** clock cluster (no middle dots or emoji prefixes, automatic adjacency spacing between battery and clock).
  - Instance-scoped bordered pill progress bar with inverted chapter ticks (white over filled, black over unfilled) in thick mode and crisp flat hairline bars in thin mode.
  - **`Bottom`**, **`Top`**, and **`Top & Bottom` (Dual)** placement modes with configurable top-bar left preset (`Author · Book Title`, `Book Title`, `Chapter Title`, `Book Title · Chapter`, `None`), an X4-style slim top progress pill **above** the status text (`Book progress`, `Chapter progress`, or `Off`; `Slim pill`, `Medium pill`, or `Hairline`; optional chapter ticks; literal `1 px` border clamped for high-DPI clarity), optional `1 px` hairline divider, automatic EPUB top-margin clearance (`ui.typeset.onSetPageMargins` instance floor without mutating saved settings), automatic bottom `battery` + `time` and progress-bar deduplication, stack-derived suppression of passive bars while the center-tap reader HUD is open (`hide_bars_on_hud`), partial E Ink top-strip refreshes, and off-screen thumbnail guarding.
- **Selection, Highlight & Dictionary Surfaces (`orbit_highlight.lua`, `orbit_dict.lua`):** Floating selection/highlight card (1-tap colors, drawer styles, inline note preview, overflow plugin buttons) and adaptive dictionary/Wikipedia card/sheet with cascade lookup breadcrumbs.
- **Non-Destructive Runtime Hooks:** Strictly gated on open documents (`ReaderUI`), instance-scoped shadows only (never mutating `bookorbit.koplugin`, `ProgressWidget`, `ReaderView`, or `G_reader_settings` globally), strict `ReaderFooter` height invariance (zero `crengine` re-pagination), single-pass Night Mode compatibility, and clean live disable/teardown with **`Stock…`** escape hatches.
- **Built-in OTA Updates (`orbit_updater.lua`):** Checks GitHub Releases (`Rosselman/orbitreader.koplugin`), follows cross-host CDN redirects cleanly, verifies `SHA256SUMS.txt` via `ffi/sha2`, extracts with pure-FFI `Archiver.Reader` (zip-slip guarded, compatible with KOReader `v2026.07+`), swaps atomically with rollback (non-`.koplugin` staging/backup paths), and prompts to restart KOReader. Accessible under **`OrbitReader Settings → Check for updates`** (plus optional passive 24h **`Automatically check for updates`**).

## Installation

1. Download **`orbitreader.koplugin.zip`** from the [Releases](https://github.com/Rosselman/orbitreader.koplugin/releases) page (do **not** use GitHub's "Source code" zip).
2. Extract the archive so the **`orbitreader.koplugin/`** folder sits inside KOReader's `plugins/` directory:
   - **Android / Onyx Boox:** `/storage/emulated/0/koreader/plugins/orbitreader.koplugin/`
   - **Kobo:** `.adds/koreader/plugins/orbitreader.koplugin/`
   - **Kindle:** `koreader/plugins/orbitreader.koplugin/`
   - **Linux:** `~/.config/koreader/plugins/orbitreader.koplugin/`
   - **macOS:** `~/Library/Application Support/koreader/plugins/orbitreader.koplugin/`
3. Restart KOReader. Every surface can be toggled independently under **`Settings → OrbitReader`** (or **`OrbitSysMenu → Device → OrbitReader Settings`**).

### Dual / Top Status Bar Tip

When using **`Top`** or **`Top & Bottom`** status-bar mode (`Settings → OrbitReader → Reader status bar → Position`), KOReader's built-in unstyled `crengine` top header can be turned off via:

> **`Bottom menu → Gear tab → Alt Status Bar → Off`** *(long-press **Off** to save as default)*

*(Note: `Top menu → Gear → Status bar → Alt status bar` only configures its fields rather than turning the header off.)*

### Onyx Boox Frontlight (Android JNI Note)

On Onyx Boox devices where stock KOReader falls back to Android's generic light driver, **`Frontlight driver = Auto`** checks `hidden_api_policy` and uses arm64-safe non-variadic `Call*MethodA` / `jvalue` JNI calls (strictly scalar `v1.3.6` `DeviceController` methods — zero array reflection or `GetIntArrayRegion`, `PushLocalFrame`/`PopLocalFrame` guarded, strict static vs instance dispatch) to probe **`Boox DeviceController (CTM 7/6)`** (`onyx_direct`, matching upstream `OnyxSdkLightsController.kt` with `LIGHT_TYPE_CTM_BR = 7`, `LIGHT_TYPE_TEMP = 6`, master power gate `LIGHT_TYPE_CTM_ALL = 4`, pure-Lua `0..32` `±1` stepping with exact pre-off step capture & sequence-guarded `80ms` post-wake restore across `Off → On`, expanded `Pan`/`PanRelease`/`Swipe`/`HoldPan` slider hitboxes, and `openFrontLight` / `closeFrontLight`) followed by `OnyxSdkLightsController` → `OnyxWarmthController` → `OnyxAdbLightsController` (skipping legacy cold-only `OnyxColorController`). Use **`OrbitReader Settings → Frontlight diagnostics…`** to inspect live channel values, `LIGHT_TYPE_*` constants, reflected methods, and `Settings.System` keys. If Android blocks reflective access via hidden-API policy, run this once over ADB via USB and restart KOReader:

```bash
adb shell settings put global hidden_api_policy 1
```

## Testing & Packaging

Run LuaJIT 2.1 bytecode compilation and the full stubbed behavioral smoke suite:

```bash
python3 tests/run_smoke.py
```

*(Requires either system `luajit` or Python `lupa` with LuaJIT 2.1.)*

Build a verified release archive (`dist/orbitreader.koplugin.zip` + `dist/SHA256SUMS.txt`):

```bash
./scripts/package_release.sh
```

See [ARCHITECTURE.md](ARCHITECTURE.md) for the multi-repo technical audit and module contracts.

## License

MIT — Copyright (c) 2026 Franco Rossel. See [LICENSE](LICENSE).
